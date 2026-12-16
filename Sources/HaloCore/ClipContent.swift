// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// What is read, shown and carried of a copy, decided from its types and bytes.
public enum ClipContent {
    public typealias Item = [(type: String, data: Data)]

    /// Types the clip queue does not read: a promise of a file rather than data, as asking for it can make the app
    /// write the file; and an image's uncompressed TIFF beside its PNG, JPEG or HEIC, as four bytes a pixel would let
    /// a screenshot's TIFF alone fill most of the queue, and apps take the compressed one.
    public static func skipped(_ type: String, among types: [String]) -> Bool {
        type.localizedCaseInsensitiveContains("promise")
            || (type == "public.tiff" && types.contains { ["public.png", "public.jpeg", "public.heic"].contains($0) })
    }

    /// The first line that is not blank, cut to 80 characters.
    public static func firstLine(_ text: String) -> String? {
        // Line by line from the top, so a long copy is not split up whole for its first words.
        var rest = text[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            let line = rest[..<end].trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { return String(line.prefix(80)) }
            rest = end == rest.endIndex ? rest[end...] : rest[rest.index(after: end)...]
        }
        return nil
    }

    /// What the other Mac takes of a copy's first item, and an image that is not PNG to convert; nil with nothing. A
    /// PNG under an app's own type (screenshot tools built with Qt write one beside a TIFF) goes as the PNG it is;
    /// failing that, `fallbackPNG`.
    public static func carried(_ item: Item, fallbackPNG: Data?) -> (items: Item, image: Data?)? {
        guard !isCopiedFile(item.map(\.type)) else { return nil }
        var items = item.filter { LinkClip.types.contains($0.type) }
        var hasPNG = items.contains { $0.type == "public.png" }
        if !hasPNG, let png = item.first(where: { $0.data.starts(with: pngSignature) })?.data ?? fallbackPNG {
            items.append(("public.png", png))
            hasPNG = true
        }
        let image = hasPNG ? nil : item.first { pictures.contains($0.type) }?.data
        guard !items.isEmpty || image != nil else { return nil }
        return (items, image)
    }

    /// A file copied in Finder or another app: its address on this Mac and its name as text (Finder adds its icon a
    /// moment later, if at all), not the file itself. None of it goes to the other Mac, where a name alone would only
    /// replace what is on the clipboard there. An item with a picture or formatted text beside the address still goes.
    public static func isCopiedFile(_ types: [String]) -> Bool {
        types.contains("public.file-url") && !types.contains { content.contains($0) }
    }

    /// Whether every item of a clipboard is a copied file, given each item's own types: then nothing of it is sent.
    public static func holdsOnlyFiles(_ items: [[String]]) -> Bool {
        !items.isEmpty && items.allSatisfy(isCopiedFile)
    }

    /// Pictures other than PNG, converted to PNG before they go.
    private static let pictures: Set = ["public.tiff", "public.jpeg", "public.heic", "com.compuserve.gif", "com.microsoft.bmp",
                                        "org.webmproject.webp", "public.jpeg-2000"]
    private static let content = pictures.union(["public.png", "public.html", "public.rtf"])

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Whether any text of a copy holds what looks like an API key or a private key.
    public static func holdsKey(_ items: [Item]) -> Bool {
        items.joined().contains { part in
            guard let encoding = textTypes[part.type] else { return false }
            return String(data: part.data, encoding: encoding).map(holdsKey) ?? false
        }
    }

    public static func holdsKey(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        var found = false
        keyPattern.enumerateMatches(in: text, range: range) { match, _, stop in
            guard let match, let token = Range(match.range, in: text).map({ text[$0] }) else { return }
            // `sk-` also starts ordinary hyphenated words; a key has digits in it.
            if !token.hasPrefix("sk-") || token.contains(where: \.isNumber) {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private static let textTypes: [String: String.Encoding] = [
        "public.utf8-plain-text": .utf8, "public.plain-text": .utf8, "public.utf16-plain-text": .utf16LittleEndian,
        "public.html": .utf8, "public.rtf": .utf8,
    ]

    private static let keyPattern = try! NSRegularExpression(pattern: [
        #"(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}"#,
        #"(?<![A-Za-z0-9_])gh[pousr]_[A-Za-z0-9]{36,}"#,
        #"(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{22,}"#,
        #"(?<![A-Za-z0-9])(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Za-z0-9])"#,
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#,
    ].joined(separator: "|"))
}
