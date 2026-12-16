// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import HaloCore
import Security

/// The socket `Halo --clips` reads the clip queue through. It listens only while the queue is on, in Halo's own
/// folder, and answers a process of the same user running this same app (checked by its code signature); everything
/// else is decided by `answer`.
final class ClipServer {
    static let url = stateURL.appendingPathComponent("clips.sock")
    /// Called on the server's own queue. Returns the encoded reply after the final permission check.
    var answer: ((ClipListing.Request) -> Data?)?
    var log: ((String) -> Void)?
    private var listener: Int32 = -1
    private var source: DispatchSourceRead?
    private static let work = DispatchQueue(label: "halo.clipserver", qos: .userInitiated)

    func start() {
        guard listener < 0 else { return }
        let path = Self.url.path
        try? FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        guard ClipSocket.fill(&address, path) else { close(fd); return }
        // Only this user may connect, from the moment the socket exists.
        let mask = umask(0o077)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(mask)
        guard bound == 0, listen(fd, 4) == 0 else {
            log?("clip queue: could not listen for Halo --clips (\(String(cString: strerror(errno))))")
            close(fd)
            return
        }
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.work)
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            self?.serve(client)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func stop() {
        guard listener >= 0 else { return }
        source?.cancel()
        source = nil
        listener = -1
        unlink(Self.url.path)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        ClipSocket.setTimeout(client, seconds: 5)
        guard Self.trusted(client) else {
            log?("clip queue: refused a connection that is not Halo itself")
            return
        }
        guard let data = ClipSocket.readFrame(client, max: ClipListing.maxRequest),
              let request = try? JSONDecoder().decode(ClipListing.Request.self, from: data) else {
            _ = ClipSocket.writeFrame(client, (try? JSONEncoder().encode(ClipListing.Reply(refusal: .badRequest))) ?? Data())
            return
        }
        guard let encoded = answer?(request) else { return }
        _ = ClipSocket.writeFrame(client, encoded)
    }

    /// The same user, and code that satisfies this app's own designated requirement: the release's Team ID, or for
    /// a development build its exact binary.
    private static func trusted(_ client: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return false }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        // SOL_LOCAL, LOCAL_PEERTOKEN from <sys/un.h>.
        guard getsockopt(client, 0, 0x006, &token, &length) == 0 else { return false }
        let tokenData = Data(bytes: &token, count: Int(length))
        var peer: SecCode?, me: SecCode?, mine: SecStaticCode?, requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &peer) == errSecSuccess,
              SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &requirement) == errSecSuccess, let peer else { return false }
        return SecCodeCheckValidity(peer, [], requirement) == errSecSuccess
    }
}

/// Socket plumbing shared by the app and the command.
enum ClipSocket {
    static func fill(_ address: inout sockaddr_un, _ path: String) -> Bool {
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = UInt8(bitPattern: byte) }
        }
        return true
    }

    /// Timeouts both ways, and no SIGPIPE when the other end has gone: that would end the whole process.
    static func setTimeout(_ fd: Int32, seconds: Int) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var time = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    static func readFrame(_ fd: Int32, max: Int) -> Data? {
        guard let header = read(fd, count: 4), let length = ClipListing.length(header), length <= max else { return nil }
        return read(fd, count: length)
    }

    static func writeFrame(_ fd: Int32, _ data: Data) -> Bool {
        let frame = ClipListing.frame(data)
        return frame.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    private static func read(_ fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            while got < count {
                let n = Darwin.read(fd, raw.baseAddress! + got, count - got)
                guard n > 0 else { return false }
                got += n
            }
            return true
        }
        return ok ? data : nil
    }
}

/// `Halo --clips`: lists the clip queue, reads one copy or clears it, through the running app. It never starts the app.
enum ClipsCommand {
    static func run(_ arguments: [String]) -> Int32 {
        let fail = { (text: String) -> Int32 in
            FileHandle.standardError.write(Data((text + "\n").utf8))
            return 2
        }
        let json = arguments.contains("--json")
        let rest = arguments.drop { $0 != "--clips" }.dropFirst().filter { !$0.hasPrefix("--") }
        let request: ClipListing.Request
        if arguments.contains("--clear") {
            guard rest.isEmpty else { return fail(DiagnosticsExport.usage) }
            request = .init(op: .clear)
        } else if let id = rest.first {
            guard rest.count == 1 else { return fail(DiagnosticsExport.usage) }
            request = .init(op: .read, id: id)
        } else {
            request = .init(op: .list)
        }
        guard DiagnosticsExport.appRunning else {
            return fail("Halo is not running. Ask the person to open Halo (open -a Halo), then run this again.")
        }
        if DiagnosticsExport.inSandbox {
            return fail("This command runs inside a sandbox (an agent's), which blocks the connection to Halo: run it again outside the sandbox.")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return fail("Could not open a socket.") }
        defer { close(fd) }
        var address = sockaddr_un()
        guard ClipSocket.fill(&address, ClipServer.url.path) else { return fail("Halo's folder path is too long for a socket.") }
        ClipSocket.setTimeout(fd, seconds: 10)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            guard errno == ENOENT || errno == ECONNREFUSED else { return fail("Could not reach Halo: \(String(cString: strerror(errno))).") }
            return fail("Halo is not listening: Clip Queue is off, or the running Halo is older than 0.9.1. "
                + "Ask the person to turn on Clip Queue in Halo's Settings → Clip Queue, or to quit and reopen Halo after an update.")
        }
        guard let body = try? JSONEncoder().encode(request), ClipSocket.writeFrame(fd, body),
              let data = ClipSocket.readFrame(fd, max: ClipListing.maxReply),
              let reply = try? JSONDecoder().decode(ClipListing.Reply.self, from: data) else {
            return fail("Halo did not answer.")
        }
        if let refusal = reply.refusal { return fail(text(refusal, id: request.id)) }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(data: (try? encoder.encode(reply)) ?? Data(), encoding: .utf8) ?? "")
        } else {
            print(ClipListing.render(reply))
        }
        return 0
    }

    private static func text(_ refusal: ClipListing.Reply.Refusal, id: String?) -> String {
        switch refusal {
        case .off: "Agents may not read or clear Clip Queue. Ask the person to turn on Let Agents Read and Clear Clip Queue in Halo's Settings → Clip Queue."
        case .queueOff: "Clip Queue is off. Ask the person to turn it on in Halo's Settings → Clip Queue."
        case .locked: "The screen is locked or the Mac is asleep; Clip Queue was emptied when that happened."
        case .changed: "The queue or its permissions changed during the read. Halo discarded the result."
        case .notFound: "No copy \(id ?? "") is in Clip Queue any more (it was pasted, taken off, cleared or expired)."
        case .ambiguous: "\(id ?? "") matches more than one copy: give more of its id."
        case .hidden: "Copy \(id ?? "") looks like a key, so Halo keeps it hidden and does not give it out."
        case .shortID: "Give at least \(ClipListing.minimumID) characters of a copy's id, as Halo --clips lists it (not its number)."
        case .badRequest: "Halo did not understand the request."
        }
    }
}

extension ClipCollector {
    struct Snapshot {
        let entries: [Queue.Entry]
        let next: Set<UUID>
        let now: Date
    }

    enum Start {
        case answered(ClipListing.Reply)
        case build(Snapshot)
    }

    /// On the main thread: what a request may see, or its answer when there is nothing to build (refused, or the queue
    /// cleared, by the same path as the shelf's Clear).
    func snapshot(for request: ClipListing.Request) -> Start {
        guard enabled else { return .answered(.init(refusal: .queueOff)) }
        guard canCollect else { return .answered(.init(refusal: .locked)) }
        if request.op == .clear {
            let count = queue.entries.count
            clear()
            return .answered(.init(cleared: count))
        }
        return .build(Snapshot(entries: queue.entries, next: Set(queue.pending.map(\.id)), now: Date()))
    }

    /// Off the main thread, from a snapshot: reading changes nothing in the queue. A key is listed without its
    /// contents and never read; a text that turns out to hold one only once converted is treated the same.
    static func reply(to request: ClipListing.Request, from snapshot: Snapshot) -> ClipListing.Reply {
        let entries = snapshot.entries
        let row = { (index: Int, read: Bool) in
            Self.row(entries[index], number: index + 1, next: snapshot.next.contains(entries[index].id), now: snapshot.now, read: read)
        }
        guard request.op == .read else { return .init(rows: entries.indices.map { row($0, false) }) }
        switch ClipListing.find(request.id ?? "", in: entries.map(\.id)) {
        case .failure(let refusal): return .init(refusal: refusal)
        case .success(let id):
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return .init(refusal: .notFound) }
            let read = row(index, true)
            return read.kind == .key ? .init(refusal: .hidden) : .init(rows: [read])
        }
    }

    private static func row(_ entry: Queue.Entry, number: Int, next: Bool, now: Date, read: Bool) -> ClipListing.Row {
        let copy = entry.payload
        let all = copy.items.flatMap { $0 }
        var row = ClipListing.Row(id: ClipListing.shortID(entry.id), number: number, secondsAgo: max(0, Int(now.timeIntervalSince(entry.at))),
                                  from: copy.from, next: next, kind: .other, bytes: entry.bytes, types: all.map(\.type))
        // Finder writes a file reference (file:///.file/id=…); its path is looked up, the file itself is not opened.
        let files = all.filter { $0.type == "public.file-url" }.compactMap { item in
            URL(dataRepresentation: item.data, relativeTo: nil).flatMap { ($0 as NSURL).filePathURL?.path }
        }
        let image = copy.dragImage
        if copy.hidden {
            row.kind = .key
            return row
        }
        if !files.isEmpty {
            row.kind = .file
            row.paths = files
            return row
        }
        let limit = read ? ClipListing.readChars : ClipListing.listChars
        if let text = text(all, limit: limit) {
            let shown = ClipListing.shown(text, limit: limit)
            row.kind = shown.kind
            row.text = shown.text
            if shown.cut { row.cut = true }
            if shown.kind == .key { return row }
            if image != nil { row.image = true }
        } else if image != nil {
            row.kind = .image
        }
        if read, let image {
            row.paths = DragFiles.file(id: entry.id, ext: image.type.preferredFilenameExtension ?? "png", data: image.data).map { [$0.path] }
            row.pixels = ClipPreview.image(image.data).map { "\(Int($0.pixels.width))×\(Int($0.pixels.height))" }
        }
        return row
    }

    /// Converted here, off the main thread; web text from a bounded start of it, without loading anything.
    private static func text(_ items: [(type: String, data: Data)], limit: Int) -> String? {
        guard let type = ClipListing.textType(items.map(\.type)), let data = items.first(where: { $0.type == type })?.data else { return nil }
        switch type {
        case "public.utf16-plain-text": return String(data: data, encoding: .utf16LittleEndian)
        case "public.rtf": return NSAttributedString(rtf: data, documentAttributes: nil)?.string
        case "public.html": return ClipListing.htmlText(String(decoding: data.prefix(limit * 32), as: UTF8.self))
        default: return String(data: data, encoding: .utf8)
        }
    }
}

extension AppDelegate {
    /// Only taking the snapshot and checking it again need the main thread. Conversion and encoding stay on the
    /// socket queue so the user can still clear the queue or revoke access while they run.
    func answerClips(_ request: ClipListing.Request) -> Data? {
        let (start, permission) = DispatchQueue.main.sync { () -> (ClipCollector.Start, Int) in
            let start = engine.agentsReadClips ? clipCollector.snapshot(for: request) : .answered(.init(refusal: .off))
            return (start, engine.agentReadEra.current)
        }
        let reply: ClipListing.Reply
        switch start {
        case .answered(let early): reply = early
        case .build(let snapshot): reply = ClipCollector.reply(to: request, from: snapshot)
        }
        var shown: [UUID] = []
        let delivery = try? reply.encodedForDelivery { rows in
            guard case .build(let snapshot) = start else { return .changed }
            return DispatchQueue.main.sync {
                guard engine.agentsReadClips else { return .off }
                guard clipCollector.enabled else { return .queueOff }
                guard clipCollector.canCollect else { return .locked }
                guard engine.agentReadEra.current == permission else { return .changed }
                // Full IDs survive reordering. A lock, clear or removal invalidates the copies it dropped.
                for row in rows {
                    let id = snapshot.entries[row.number - 1].id
                    guard clipCollector.queue.entry(id) != nil else { return .changed }
                }
                // What the reply reveals: a listing shows text and paths, not images; a key is never shown.
                shown = rows.filter { $0.kind != .key && (request.op == .read || $0.kind != .image) }
                    .map { snapshot.entries[$0.number - 1].id }
                return nil
            }
        }
        guard let (result, data) = delivery else { return nil }
        DispatchQueue.main.async { [weak self] in self?.noteClips(request, result, shown: shown) }
        return data
    }

    private func noteClips(_ request: ClipListing.Request, _ reply: ClipListing.Reply, shown: [UUID]) {
        if let refusal = reply.refusal {
            clipCollector.log?("clip queue: Halo --clips refused (\(refusal.rawValue))")
            return
        }
        if let cleared = reply.cleared {
            clipCollector.log?("clip queue: Halo --clips cleared \(cleared) \(cleared == 1 ? "copy" : "copies")")
            clipCollector.noteAgentCleared()
        } else {
            let rows = reply.rows ?? []
            clipCollector.log?("clip queue: Halo --clips \(request.op == .read ? "read" : "listed") \(rows.count) \(rows.count == 1 ? "copy" : "copies"): "
                + rows.map { "\($0.kind.rawValue) \($0.bytes)" }.joined(separator: ", "))
            if !rows.isEmpty { clipCollector.noteAgent(read: shown, count: rows.count) }
        }
        renderLink()
    }
}
