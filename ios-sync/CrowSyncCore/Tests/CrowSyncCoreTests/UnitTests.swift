import XCTest
import CryptoKit
@testable import CrowSyncCore

final class GlobTests: XCTestCase {
    func testRules() {
        XCTAssertTrue(GlobSet.match("session.lock", "session.lock"))
        XCTAssertFalse(GlobSet.match("session.lock", "a/session.lock"))
        XCTAssertTrue(GlobSet.match("**/*_new", "level.dat_new"))
        XCTAssertTrue(GlobSet.match("**/*_new", "data/minecraft/raids.dat_new"))
        XCTAssertTrue(GlobSet.match("**", "a/b/c"))
        XCTAssertTrue(GlobSet.match("**/._*", "._x"))
        XCTAssertTrue(GlobSet.match("a/**/b", "a/b"))
        XCTAssertTrue(GlobSet.match("a/**/b", "a/x/y/b"))
        XCTAssertFalse(GlobSet.match("*", "a/b"))
        XCTAssertTrue(GlobSet.match("r.?.?.mca", "r.0.1.mca"))
        XCTAssertFalse(GlobSet.match("?", "/"))
        XCTAssertFalse(GlobSet.match("Progress.json", "progress.json"))
        XCTAssertTrue(GlobSet.match("progress.json", "progress.json"))
        XCTAssertFalse(GlobSet.match("[ab]", "a")) // no character classes
        XCTAssertTrue(GlobSet.match("[ab]", "[ab]"))
        // NFC and NFD are different names on disk
        XCTAssertFalse(GlobSet.match("caf\u{e9}", "cafe\u{301}"))
        let set = GlobSet(include: ["**"], exclude: ["session.lock", "**/*_new", "**/.DS_Store", "**/._*", "**/Thumbs.db"])
        XCTAssertTrue(set.matches("level.dat"))
        XCTAssertFalse(set.matches(".DS_Store"))
        XCTAssertFalse(set.matches("x/Thumbs.db"))
        XCTAssertTrue(set.matches("x/session.lock"))
    }

    func testStreamKey() {
        let k = streamKey(folder: "New World (1)")
        XCTAssertEqual(k, "w-" + String(sha256Hex(Data("New World (1)".utf8)).prefix(16)))
        XCTAssertEqual(streamKey(folder: "cafe\u{301}"), streamKey(folder: "caf\u{e9}"))
        XCTAssertTrue(SyncEngine.isStreamKey(k))
    }

    func testBackoff() {
        XCTAssertEqual((0..<6).map { Backoff.delay(attempt: $0) }, [5, 15, 60, 300, 300, 300])
        XCTAssertTrue(SyncError.network("x").isRetryable)
        XCTAssertTrue(SyncError.server(503).isRetryable)
        XCTAssertFalse(SyncError.forbidden.isRetryable)
        XCTAssertEqual(SyncError.forbidden.description, "Check your key")
    }
}

final class ConfigTests: XCTestCase {
    func testLockMustStayInsideSave() throws {
        for path in ["/session.lock", "../session.lock", "a/../../session.lock", "", "a\\b", "a\u{0}b"] {
            XCTAssertThrowsError(try GameConfig(appId: "test", savesId: "save", split: "folders", lock: path,
                                                 include: ["**"], exclude: [], root: tempDir()))
        }
        XCTAssertNoThrow(try GameConfig(appId: "test", savesId: "save", split: "folders", lock: "session.lock",
                                        include: ["**"], exclude: [], root: tempDir()))
    }
}

final class HeadTests: XCTestCase {
    let sample = """
    {
      "format": 1,
      "gameId": "minecraft-horizon.worlds",
      "stream": "w-3f9c2a1b7e4d0c55",
      "name": "New World (1)",
      "revision": "6b1e2c1e-8f0a-4d7e-9a51-0c3d2b7f9e10",
      "parent": "0f4a9d3c-1b2e-4c5d-8e6f-7a8b9c0d1e2f",
      "device": { "id": "a3c1", "name": "Worc's iPhone", "platform": "ios" },
      "createdAt": "2026-11-27T18:04:11Z",
      "snapshot": { "key": "snapshots/6b1e2c1e-8f0a-4d7e-9a51-0c3d2b7f9e10.zip", "format": "zip-store-v1",
                    "sha256": "9f86d0", "size": 61833216, "files": 412 },
      "encryption": null,
      "game": { "build": "0.2.0.95", "dataVersion": 4671, "mods": ["jei@1.2.0"] },
      "history": ["6b1e2c1e-8f0a-4d7e-9a51-0c3d2b7f9e10", "0f4a9d3c-1b2e-4c5d-8e6f-7a8b9c0d1e2f", "c2d3"],
      "pinned": [ { "revision": "c2d3", "reason": "conflict", "device": "Linux PC",
                    "createdAt": "2026-11-27T17:50:00Z", "size": 60011520 } ]
    }
    """

    func testDecodeSpecExampleAndRoundTrip() throws {
        let h = try Head.decode(Data(sample.utf8))
        XCTAssertEqual(h.snapshot.size, 61833216)
        XCTAssertEqual(h.pinned.first?.device, "Linux PC")
        XCTAssertEqual(h.game?.dataVersion, 4671)
        XCTAssertEqual(try Head.decode(try h.encoded()), h)
    }

    func testNullsAreWritten() throws {
        var h = try Head.decode(Data(sample.utf8))
        h.parent = nil
        let obj = try JSONSerialization.jsonObject(with: try h.encoded()) as! [String: Any]
        XCTAssertTrue(obj["parent"] is NSNull)
        XCTAssertTrue(obj["encryption"] is NSNull)
        XCTAssertFalse(String(decoding: try h.encoded(), as: UTF8.self).contains("\\/"))
    }

    func testRejectsUnsafeRevisionPaths() {
        for replacement in ["../other", "x/y", "x\\\\y", ""] {
            let data = Data(sample.replacingOccurrences(of: "c2d3", with: replacement).utf8)
            XCTAssertThrowsError(try Head.decode(data))
        }
    }

    func testRefusesUnknown() {
        for (from, to) in [("\"format\": 1", "\"format\": 2"), ("\"encryption\": null", "\"encryption\": {\"alg\": \"x\"}"),
                           ("\"zip-store-v1\"", "\"zip-delta-v2\"")] {
            XCTAssertThrowsError(try Head.decode(Data(sample.replacingOccurrences(of: from, with: to).utf8))) {
                guard case SyncError.unsupported = $0 else { return XCTFail("\(from): \($0)") }
            }
        }
    }
}
