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
        var items = item.filter { LinkClip.types.contains($0.type) }
        var hasPNG = items.contains { $0.type == "public.png" }
        if !hasPNG, let png = item.first(where: { $0.data.starts(with: pngSignature) })?.data ?? fallbackPNG {
            items.append(("public.png", png))
            hasPNG = true
        }
        let image = hasPNG ? nil : item.first { ["public.tiff", "public.jpeg", "public.heic"].contains($0.type) }?.data
        guard !items.isEmpty || image != nil else { return nil }
        return (items, image)
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
}
