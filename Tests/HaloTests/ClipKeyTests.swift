// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import HaloCore

/// Which copies the clip queue keeps hidden as keys. The keys below are made up.
final class ClipKeyTests: XCTestCase {
    func testKeysAreFound() {
        let keys = [
            "sk-proj-Ab3dEfGh1jKlMnOpQrStUvWx",
            "sk-ant-api03-abcDEF123ghiJKL456mno",
            "sk-1234567890abcdefghijKLMN",
            "ghp_" + String(repeating: "aB3", count: 12),
            "gho_" + String(repeating: "Zz9", count: 12),
            "github_pat_11ABCDEFG0123456789_abcdefghijklmnop",
            "AKIAIOSFODNN7EXAMPLE",
            "ASIAY34FZKBOKMUTVV7A",
            "-----BEGIN RSA PRIVATE KEY-----\nMIIEow...",
            "-----BEGIN OPENSSH PRIVATE KEY-----",
            "-----BEGIN PRIVATE KEY-----",
            "-----BEGIN ENCRYPTED PRIVATE KEY-----",
            "-----BEGIN PGP PRIVATE KEY BLOCK-----",
        ]
        for key in keys {
            XCTAssertTrue(ClipContent.holdsKey(key), key)
            XCTAssertTrue(ClipContent.holdsKey("OPENAI_API_KEY=\(key)\n"), "after =: \(key)")
            XCTAssertTrue(ClipContent.holdsKey("export X=\"\(key)\" # mine"), "quoted: \(key)")
        }
    }

    func testOrdinaryTextIsNotAKey() {
        let texts = [
            "git status",
            "task-runner-for-the-nightly-builds-2026",
            "sk-learn is the old name of scikit-learn",
            "sk-some-very-long-hyphenated-slug-without-digits",
            "disk-cleanup-tool-version-2026-11-29-build",
            "ghp_short",
            "AKIAIOSFODNN7EXAMPLEX",
            "XAKIAIOSFODNN7EXAMPLE",
            "akiaiosfodnn7example",
            "-----BEGIN PUBLIC KEY-----",
            "-----BEGIN CERTIFICATE-----",
            "-----BEGIN PGP PUBLIC KEY BLOCK-----",
            "",
        ]
        for text in texts { XCTAssertFalse(ClipContent.holdsKey(text), text) }
    }

    func testOnlyTextTypesAreRead() {
        let key = Data("ghp_\(String(repeating: "aB3", count: 12))".utf8)
        XCTAssertTrue(ClipContent.holdsKey([[("public.utf8-plain-text", key)]]))
        XCTAssertTrue(ClipContent.holdsKey([[("public.png", Data([1])), ("public.html", key)]]))
        XCTAssertTrue(ClipContent.holdsKey([[("public.png", Data([1]))], [("public.utf8-plain-text", key)]]), "a later item")
        // As apps write it: little-endian, with or without a byte order mark.
        for utf16 in ["AKIAIOSFODNN7EXAMPLE".data(using: .utf16)!, "AKIAIOSFODNN7EXAMPLE".data(using: .utf16LittleEndian)!] {
            XCTAssertTrue(ClipContent.holdsKey([[("public.utf16-plain-text", utf16)]]))
        }
        XCTAssertFalse(ClipContent.holdsKey([[("public.png", key)]]), "an image's bytes are not text")
        XCTAssertFalse(ClipContent.holdsKey([[("public.file-url", key)]]), "a path is not read as a key")
    }
}
