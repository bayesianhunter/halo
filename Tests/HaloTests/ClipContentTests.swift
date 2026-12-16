// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// Which types of a copy the clip queue reads, the line the shelf shows, and what goes to the other Mac.
final class ClipContentTests: XCTestCase {
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2])
    let tiff = Data("tiff".utf8)

    func testFilePromisesAndATIFFBesideACompressedImageAreNotRead() {
        XCTAssertTrue(ClipContent.skipped("com.apple.pasteboard.promised-file-url", among: []))
        for compressed in ["public.png", "public.jpeg", "public.heic"] {
            XCTAssertTrue(ClipContent.skipped("public.tiff", among: ["public.tiff", compressed]), compressed)
        }
        XCTAssertFalse(ClipContent.skipped("public.tiff", among: ["public.tiff"]), "a TIFF alone is the image")
        XCTAssertFalse(ClipContent.skipped("public.png", among: ["public.png", "public.tiff"]))
        XCTAssertFalse(ClipContent.skipped("public.utf8-plain-text", among: ["public.utf8-plain-text"]))
    }

    func testTheFirstLineSkipsBlankLinesAndIsCut() {
        XCTAssertEqual(ClipContent.firstLine("\n  \n  git status  \nmore"), "git status")
        XCTAssertEqual(ClipContent.firstLine("one\r\ntwo"), "one")
        XCTAssertNil(ClipContent.firstLine(" \n\t\n"))
        XCTAssertEqual(ClipContent.firstLine(String(repeating: "a", count: 100))?.count, 80)
    }

    func testOnlyTypesTheOtherMacTakesGo() {
        let text = Data("hi".utf8)
        let carried = ClipContent.carried([("public.utf8-plain-text", text), ("public.url", text), ("com.app.own", text)],
                                          fallbackPNG: nil)
        XCTAssertEqual(carried?.items.map(\.type), ["public.utf8-plain-text"])
        XCTAssertNil(carried?.image)
        XCTAssertNil(ClipContent.carried([("public.file-url", text)], fallbackPNG: nil), "a file stays here")
    }

    func testACopiedFileStaysHere() {
        let name = Data("photo.png".utf8), url = Data("file:///.file/id=6571367.849734".utf8)
        let finder = [("public.file-url", url), ("public.utf16-external-plain-text", name), ("public.utf8-plain-text", name)]
        XCTAssertNil(ClipContent.carried(finder, fallbackPNG: nil), "not its name alone")
        XCTAssertNil(ClipContent.carried(finder + [("com.apple.icns", Data([1]))], fallbackPNG: nil), "nor its icon")
        XCTAssertFalse(ClipContent.isCopiedFile(["public.file-url", "public.png"]), "a picture beside the address")
        XCTAssertFalse(ClipContent.isCopiedFile(["public.file-url", "public.html", "public.utf8-plain-text"]))
        XCTAssertFalse(ClipContent.isCopiedFile(["public.utf8-plain-text", "com.apple.icns"]))
        XCTAssertFalse(ClipContent.isCopiedFile(["public.file-url", "public.utf8-plain-text", "com.compuserve.gif"]))
        let gif = ClipContent.carried([("public.file-url", url), ("public.utf8-plain-text", name), ("com.compuserve.gif", Data([7]))],
                                      fallbackPNG: nil)
        XCTAssertEqual(gif?.image, Data([7]), "the picture goes too, not the name alone")
    }

    func testAClipboardOfFilesOnlyStaysHere() {
        let file = ["public.file-url", "public.utf8-plain-text", "com.apple.icns"]
        XCTAssertTrue(ClipContent.holdsOnlyFiles([file]))
        XCTAssertTrue(ClipContent.holdsOnlyFiles([file, ["public.file-url"]]), "several files")
        XCTAssertFalse(ClipContent.holdsOnlyFiles([["public.file-url"], ["public.tiff"]]), "a picture beside the file")
        XCTAssertFalse(ClipContent.holdsOnlyFiles([["public.file-url"], ["public.utf8-plain-text"]]), "text beside the file")
        XCTAssertFalse(ClipContent.holdsOnlyFiles([]))
    }

    func testAPNGUnderAnAppsOwnTypeGoesAsPNGBeforeTheFallback() {
        let fallback = Data("fallback".utf8)
        let qt = ClipContent.carried([("public.tiff", tiff), ("com.trolltech.anymime.image--png", png)], fallbackPNG: fallback)
        XCTAssertEqual(qt?.items.map(\.type), ["public.png"])
        XCTAssertEqual(qt?.items.first?.data, png)
        XCTAssertNil(qt?.image, "no TIFF to convert once there is a PNG")
        let prepared = ClipContent.carried([("public.tiff", tiff)], fallbackPNG: fallback)
        XCTAssertEqual(prepared?.items.first?.data, fallback)
    }

    func testAnImageThatIsNotPNGIsConvertedInItemOrder() {
        let jpeg = Data("jpeg".utf8)
        let carried = ClipContent.carried([("public.jpeg", jpeg), ("public.tiff", tiff)], fallbackPNG: nil)
        XCTAssertEqual(carried?.items.count, 0)
        XCTAssertEqual(carried?.image, jpeg)
    }
}
