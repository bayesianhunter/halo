// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// What `Halo --clips` asks the running app and what it gets back: the clip queue as rows, one per copy. The rules
/// that keep a key or an over-long text out are applied by the app when it builds the rows, not by the command.
public enum ClipListing {
    /// Characters of text a row carries when the queue is listed; reading one copy gives up to `readChars`.
    public static let listChars = 2000
    public static let readChars = 1_000_000
    /// Each frame on the socket: a 4-byte big-endian length, then JSON.
    public static let maxRequest = 4096
    public static let maxReply = 16 * 1024 * 1024

    public struct Request: Codable, Equatable {
        public enum Op: String, Codable { case list, read, clear }
        public var op: Op
        /// The first characters of a copy's id, for `read`.
        public var id: String?
        public init(op: Op, id: String? = nil) {
            self.op = op
            self.id = id
        }
    }

    public struct Row: Codable, Equatable {
        public enum Kind: String, Codable { case text, image, file, key, other }
        public var id: String
        /// 1 for the oldest, as the shelf orders them.
        public var number: Int
        public var secondsAgo: Int
        /// The paired Mac's name when the copy came from it.
        public var from: String?
        /// In the run the paste shortcut pastes next.
        public var next: Bool
        public var kind: Kind
        public var bytes: Int
        public var types: [String]
        public var text: String?
        /// The text was cut to the limit.
        public var cut: Bool?
        /// A text that is also an image: reading the copy writes the image out too.
        public var image: Bool?
        /// A copied file's path on this Mac, or, when one copy is read, the image written out for it.
        public var paths: [String]?
        public var pixels: String?

        public init(id: String, number: Int, secondsAgo: Int, from: String?, next: Bool, kind: Kind, bytes: Int, types: [String]) {
            self.id = id
            self.number = number
            self.secondsAgo = secondsAgo
            self.from = from
            self.next = next
            self.kind = kind
            self.bytes = bytes
            self.types = types
        }
    }

    public struct Reply: Codable, Equatable {
        public enum Refusal: String, Codable, Error { case off, queueOff, locked, changed, notFound, ambiguous, hidden, shortID, badRequest }
        public var schemaVersion = 1
        public var rows: [Row]?
        public var cleared: Int?
        public var refusal: Refusal?
        public init(rows: [Row]? = nil, cleared: Int? = nil, refusal: Refusal? = nil) {
            self.rows = rows
            self.cleared = cleared
            self.refusal = refusal
        }

        /// Recheck after the potentially large JSON is ready. A refusal replaces both the bytes going to the
        /// command and the result recorded by the app. A completed clear has no rows and must still be reported.
        public func encodedForDelivery(recheck: ([Row]) -> Refusal?) throws -> (reply: Reply, data: Data) {
            let encoder = JSONEncoder()
            let data = try encoder.encode(self)
            guard let rows, let reason = recheck(rows) else { return (self, data) }
            let denied = Reply(refusal: reason)
            return (denied, try encoder.encode(denied))
        }
    }

    public static func shortID(_ id: UUID) -> String { String(id.uuidString.prefix(8)).lowercased() }
    /// Fewer characters could name a copy by chance, such as a row's number taken for its id.
    public static let minimumID = 4

    /// The copy an id prefix names; `.ambiguous` when it names more than one.
    public static func find(_ prefix: String, in ids: [UUID]) -> Result<UUID, Reply.Refusal> {
        let prefix = prefix.lowercased()
        guard prefix.count >= minimumID else { return .failure(.shortID) }
        let found = ids.filter { $0.uuidString.lowercased().hasPrefix(prefix) }
        guard let first = found.first else { return .failure(.notFound) }
        return found.count == 1 ? .success(first) : .failure(.ambiguous)
    }

    /// The type a copy's text is taken from: plain text first, then rich text or web text, which the app converts.
    public static func textType(_ types: [String]) -> String? {
        ["public.utf8-plain-text", "public.plain-text", "public.utf16-plain-text", "public.rtf", "public.html"]
            .first(where: types.contains)
    }

    /// What a row gives of a copy's text: nothing if it holds what looks like a key once converted (scanned whole,
    /// before it is cut), else the text cut to `limit`.
    public static func shown(_ text: String, limit: Int) -> (kind: Row.Kind, text: String?, cut: Bool) {
        guard !ClipContent.holdsKey(text) else { return (.key, nil, false) }
        let cut = cut(text, to: limit)
        return (.text, cut.text, cut.cut)
    }

    /// Web text as plain text, without a web engine (nothing is loaded): scripts and styles dropped, block ends as line
    /// breaks, other tags removed, character references decoded.
    public static func htmlText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "(?is)<(script|style|head)\\b.*?</\\1\\s*>|<!--.*?-->", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>|</(p|div|li|tr|h[1-6]|pre|blockquote)\\s*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</t[dh]\\s*>", with: "\t", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        return decodeReferences(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}"]

    private static func decodeReferences(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let pattern = try! NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]{2,6});")
        var out = ""
        var last = text.startIndex
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
            let ref = text[name]
            var decoded: String?
            if ref.hasPrefix("#x") || ref.hasPrefix("#X") {
                decoded = UInt32(ref.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if ref.hasPrefix("#") {
                decoded = UInt32(ref.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                decoded = named[ref.lowercased()]
            }
            out += text[last..<whole.lowerBound]
            out += decoded ?? String(text[whole])
            last = whole.upperBound
        }
        return out + text[last...]
    }

    /// Text cut to `limit` characters, and whether it was.
    public static func cut(_ text: String, to limit: Int) -> (text: String, cut: Bool) {
        text.count > limit ? (String(text.prefix(limit)), true) : (text, false)
    }

    public static func frame(_ data: Data) -> Data {
        var length = UInt32(data.count).bigEndian
        return Data(bytes: &length, count: 4) + data
    }

    public static func length(_ header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        return header.reduce(0) { $0 << 8 | Int($1) }
    }

    /// For a person or an agent reading the command's output: each copy's facts, then its text as it is.
    public static func render(_ reply: Reply) -> String {
        if let cleared = reply.cleared { return "Cleared \(cleared) cop\(cleared == 1 ? "y" : "ies") from Clip Queue." }
        guard let rows = reply.rows else { return "" }
        guard !rows.isEmpty else { return "Clip Queue is empty." }
        return rows.map { row in
            var facts = ["#\(row.number)", row.id, ago(row.secondsAgo), row.from.map { "from \($0)" } ?? "copied here", row.kind.rawValue,
                         size(row.bytes)]
            if let pixels = row.pixels { facts.append(pixels) }
            if row.next { facts.append("pastes next") }
            var lines = [facts.joined(separator: " · ")]
            switch row.kind {
            case .key: lines.append("(looks like a key: hidden, not readable here)")
            case .text: if let text = row.text { lines.append(text) }
            case .image, .file, .other: break
            }
            if row.cut == true {
                let count = row.text?.count ?? 0
                lines.append("(cut at \(count) characters\(count == listChars ? ": Halo --clips \(row.id) gives up to \(readChars)" : ""))")
            }
            lines += row.paths ?? []
            if row.kind == .image || row.image == true, row.paths == nil {
                lines.append("(\(row.kind == .image ? "" : "also an image: ")Halo --clips \(row.id) writes the image to a file and gives its path)")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private static func ago(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds) s ago" : "\(seconds / 60) min ago"
    }

    private static func size(_ bytes: Int) -> String {
        bytes < 1024 ? "\(bytes) B" : bytes < 1024 * 1024 ? "\(bytes / 1024) KB" : String(format: "%.1f MB", Double(bytes) / 1048576)
    }
}
