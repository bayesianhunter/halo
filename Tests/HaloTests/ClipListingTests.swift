// SPDX-License-Identifier: GPL-3.0-only
import HaloCore
import XCTest

final class ClipListingTests: XCTestCase {
    func testRevokedReadReplacesTheEncodedContentsAndTheLoggedReply() throws {
        var row = ClipListing.Row(id: "abcdef01", number: 1, secondsAgo: 0, from: nil, next: true, kind: .text, bytes: 5, types: [])
        row.text = "hello"
        row.paths = ["/tmp/copy.png"]
        let read = ClipListing.Reply(rows: [row])
        for reason in [ClipListing.Reply.Refusal.off, .queueOff, .locked, .changed] {
            let delivery = try read.encodedForDelivery { _ in reason }
            XCTAssertEqual(delivery.reply, .init(refusal: reason))
            XCTAssertEqual(try JSONDecoder().decode(ClipListing.Reply.self, from: delivery.data), delivery.reply)
        }
        let allowed = try read.encodedForDelivery { _ in nil }
        XCTAssertEqual(try JSONDecoder().decode(ClipListing.Reply.self, from: allowed.data), read)
    }

    func testRecheckAppliesToEmptyListsButNotCompletedClearsOrRefusals() throws {
        let list = try ClipListing.Reply(rows: []).encodedForDelivery { _ in .locked }
        XCTAssertEqual(list.reply.refusal, .locked)
        for reply in [ClipListing.Reply(cleared: 2), .init(refusal: .hidden)] {
            let delivery = try reply.encodedForDelivery { _ in
                XCTFail("No clipboard contents to recheck")
                return .off
            }
            XCTAssertEqual(try JSONDecoder().decode(ClipListing.Reply.self, from: delivery.data), reply)
        }
    }

    func testAnIDPrefixNamesOneCopy() {
        let a = UUID(uuidString: "ABCDEF01-0000-0000-0000-000000000001")!, b = UUID(uuidString: "ABCDEF02-0000-0000-0000-000000000002")!
        XCTAssertEqual(ClipListing.shortID(a), "abcdef01")
        XCTAssertEqual(try ClipListing.find("ABCDEF01", in: [a, b]).get(), a)
        XCTAssertEqual(try ClipListing.find("abcdef02", in: [a, b]).get(), b)
        XCTAssertEqual(ClipListing.find("abcdef", in: [a, b]), .failure(.ambiguous))
        XCTAssertEqual(ClipListing.find("ffff", in: [a, b]), .failure(.notFound))
        XCTAssertEqual(ClipListing.find("", in: [a, b]), .failure(.shortID))
        XCTAssertEqual(ClipListing.find("a", in: [a, b]), .failure(.shortID), "a row number is not an id")
    }

    func testPlainTextComesBeforeRichAndWebText() {
        XCTAssertEqual(ClipListing.textType(["public.html", "public.rtf", "public.utf8-plain-text"]), "public.utf8-plain-text")
        XCTAssertEqual(ClipListing.textType(["public.html", "public.rtf"]), "public.rtf")
        XCTAssertEqual(ClipListing.textType(["public.html"]), "public.html")
        XCTAssertNil(ClipListing.textType(["public.png", "public.file-url"]))
    }

    func testTextIsCutToTheLimit() {
        XCTAssertEqual(ClipListing.cut("short", to: 10).cut, false)
        let long = ClipListing.cut(String(repeating: "字", count: 2001), to: ClipListing.listChars)
        XCTAssertEqual(long.text.count, 2000)
        XCTAssertTrue(long.cut)
    }

    func testFramesCarryTheirLength() {
        let frame = ClipListing.frame(Data("hello".utf8))
        XCTAssertEqual(Array(frame.prefix(4)), [0, 0, 0, 5])
        XCTAssertEqual(ClipListing.length(frame.prefix(4)), 5)
        XCTAssertNil(ClipListing.length(Data([0, 1])))
    }

    func testAKeyIsListedWithoutItsText() {
        var key = ClipListing.Row(id: "abcdef01", number: 1, secondsAgo: 5, from: nil, next: true, kind: .key, bytes: 40,
                                  types: ["public.utf8-plain-text"])
        key.text = nil
        var text = ClipListing.Row(id: "abcdef02", number: 2, secondsAgo: 90, from: "MacBook Pro", next: false, kind: .text, bytes: 5,
                                   types: ["public.utf8-plain-text"])
        text.text = "hello"
        let output = ClipListing.render(.init(rows: [key, text]))
        XCTAssertTrue(output.contains("#1 · abcdef01 · 5 s ago · copied here · key · 40 B · pastes next"))
        XCTAssertTrue(output.contains("hidden, not readable"))
        XCTAssertTrue(output.contains("#2 · abcdef02 · 1 min ago · from MacBook Pro · text · 5 B\nhello"))
        XCTAssertEqual(ClipListing.render(.init(rows: [])), "Clip Queue is empty.")
        XCTAssertEqual(ClipListing.render(.init(cleared: 1)), "Cleared 1 copy from Clip Queue.")
    }

    func testTheJSONKeepsItsShapeAndOmitsWhatIsNotThere() throws {
        let row = ClipListing.Row(id: "abcdef01", number: 1, secondsAgo: 0, from: nil, next: false, kind: .key, bytes: 1, types: [])
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(ClipListing.Reply(rows: [row])), encoding: .utf8))
        XCTAssertTrue(json.contains("\"schemaVersion\":1"))
        XCTAssertFalse(json.contains("\"text\""), "a key has no text field at all")
        let request = try JSONDecoder().decode(ClipListing.Request.self, from: Data(#"{"op":"read","id":"abc"}"#.utf8))
        XCTAssertEqual(request, .init(op: .read, id: "abc"))
    }

    func testATextThatHoldsAKeyOnceConvertedIsWithheld() {
        let shown = ClipListing.shown("token: ghp_" + String(repeating: "a", count: 36), limit: ClipListing.listChars)
        XCTAssertEqual(shown.kind, .key)
        XCTAssertNil(shown.text)
        let plain = ClipListing.shown(String(repeating: "x", count: 2001), limit: ClipListing.listChars)
        XCTAssertEqual(plain.kind, .text)
        XCTAssertEqual(plain.text?.count, ClipListing.listChars)
        XCTAssertTrue(plain.cut)
    }

    func testATextThatIsAlsoAnImageSaysSo() {
        var row = ClipListing.Row(id: "abcdef01", number: 1, secondsAgo: 5, from: nil, next: false, kind: .text, bytes: 10,
                                  types: ["public.utf8-plain-text", "public.tiff"])
        row.text = "A1\tB1"
        row.image = true
        XCTAssertTrue(ClipListing.render(.init(rows: [row])).contains("also an image: Halo --clips abcdef01"))
    }

    func testWebTextReadsAsPlainText() {
        let html = "<html><head><style>p{}</style></head><body><p>Hi&nbsp;there &amp; you</p><script>x()</script>"
            + "<table><tr><td>A1</td><td>B1</td></tr></table>&#103;hp_&#x61;bc &bogus;</body></html>"
        XCTAssertEqual(ClipListing.htmlText(html), "Hi\u{A0}there & you\nA1\tB1\t\nghp_abc &bogus;")
        let key = "<b>&#103;hp_" + String(repeating: "&#97;", count: 36) + "</b>"
        XCTAssertEqual(ClipListing.shown(ClipListing.htmlText(key), limit: ClipListing.listChars).kind, .key)
    }
}
