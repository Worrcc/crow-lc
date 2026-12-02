import XCTest
@testable import CrowSyncCore

/// One simulated device: its own game root, Crow data and cache, sharing a FakePC with others.
struct Device {
    let engine: SyncEngine
    let store: PCStore
    let game: GameConfig
    let root: URL

    init(_ pc: FakePC, _ name: String, folders: Bool) throws {
        let base = tempDir(name)
        root = base.appendingPathComponent(folders ? "home/Documents/saves" : "home/Documents")
        store = try PCStore(endpoint: URL(string: "https://fake.example")!, token: "secret", fingerprint: "", transport: pc)
        engine = try SyncEngine(store: store, prefix: "worc", device: DeviceInfo(id: UUID().uuidString.lowercased(), name: name),
                                dataDir: base.appendingPathComponent("crow-data"), cacheDir: base.appendingPathComponent("crow-cache"))
        engine.now = { pc.now }
        game = folders
            ? try GameConfig(appId: "minecraft-horizon", savesId: "worlds", split: "folders", lock: "session.lock",
                             include: ["**"], exclude: ["session.lock", "**/*_new", "**/.DS_Store", "**/._*", "**/Thumbs.db"], root: root)
            : try GameConfig(appId: "crow-test-app", savesId: "progress", split: "none", lock: nil,
                             include: ["progress.json"], exclude: [], root: root)
    }

    func sync(_ s: StreamRef = main) async throws -> SyncOutcome { try await engine.sync(game, s) }

    func world(_ name: String) -> StreamRef { StreamRef(key: streamKey(folder: name), folder: name) }

    func syncAll() async throws -> [String] {
        var out = [String]()
        for s in try await engine.streams(game) { out.append(kind(try await engine.sync(game, s))) }
        return out
    }
}

let main = StreamRef(key: "main", folder: "main")

/// XCTAssert's autoclosures cannot await.
func assertKind(_ o: @autoclosure () async throws -> SyncOutcome, _ want: String, file: StaticString = #filePath, line: UInt = #line) async throws {
    let got = try await o()
    XCTAssertEqual(kind(got), want, "\(got)", file: file, line: line)
}

func assertEq<T: Equatable>(_ a: @autoclosure () async throws -> T, _ b: T, file: StaticString = #filePath, line: UInt = #line) async throws {
    let got = try await a()
    XCTAssertEqual(got, b, file: file, line: line)
}

func kind(_ o: SyncOutcome) -> String {
    switch o {
    case .nothing: return "nothing"
    case .upToDate: return "upToDate"
    case .pushed: return "pushed"
    case .pulled: return "pulled"
    case .adopted: return "adopted"
    case .inUse: return "inUse"
    case .conflict: return "conflict"
    case .deletedHere: return "deletedHere"
    case .ignored: return "ignored"
    }
}

final class EngineTests: XCTestCase {
    let testHead = "worc/crow/v1/crow-test-app.progress/main/head.json"

    func head(_ pc: FakePC, _ key: String? = nil) throws -> Head {
        try Head.decode(pc.objects[key ?? testHead]!.data)
    }

    func snapshots(_ pc: FakePC, _ base: String = "worc/crow/v1/crow-test-app.progress/main/snapshots/") -> [String] {
        pc.objects.keys.filter { $0.hasPrefix(base) }.sorted()
    }

    /// phone and pc with the Test App in sync at `{"taps":1}`.
    func inSync(folders: Bool = false) async throws -> (FakePC, Device, Device) {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: folders)
        let b = try Device(pc, "B", folders: folders)
        if folders {
            writeFile(a.root, "World/level.dat", "lvl-1")
            try await assertEq(await a.syncAll(), ["pushed"])
            try await assertEq(await b.syncAll(), ["pulled"])
        } else {
            writeFile(a.root, "progress.json", "{\"taps\":1}")
            try await assertKind(await a.sync(), "pushed")
            try await assertKind(await b.sync(), "pulled")
        }
        return (pc, a, b)
    }

    func testFirstPushPullEditAndUpToDate() async throws {
        let pc = FakePC()
        let phone = try Device(pc, "iPhone", folders: false)
        let desktop = try Device(pc, "Linux PC", folders: false)
        writeFile(phone.root, "progress.json", "{\"taps\":1}")
        writeFile(phone.root, "other.txt", "not synced")
        try await assertKind(await desktop.sync(), "nothing")
        try await assertKind(await phone.sync(), "pushed")

        let h1 = try head(pc)
        XCTAssertNil(h1.parent)
        XCTAssertEqual(h1.history, [h1.revision])
        XCTAssertEqual(h1.device.name, "iPhone")
        XCTAssertEqual(h1.gameId, "crow-test-app.progress")
        XCTAssertEqual(h1.snapshot.files, 1)
        let zip = pc.objects["worc/crow/v1/crow-test-app.progress/main/" + h1.snapshot.key]!.data
        XCTAssertEqual(sha256Hex(zip), h1.snapshot.sha256)
        XCTAssertEqual(Int64(zip.count), h1.snapshot.size)
        XCTAssertEqual(h1.revision, h1.revision.lowercased())
        try await assertKind(await phone.sync(), "upToDate")

        try await assertKind(await desktop.sync(), "pulled")
        XCTAssertEqual(readFile(desktop.root, "progress.json"), "{\"taps\":1}")
        XCTAssertNil(readFile(desktop.root, "other.txt"))
        try await assertKind(await desktop.sync(), "upToDate")

        writeFile(desktop.root, "progress.json", "{\"taps\":22}")
        try await assertKind(await desktop.sync(), "pushed")
        let h2 = try head(pc)
        XCTAssertEqual(h2.parent, h1.revision)
        XCTAssertEqual(h2.history, [h2.revision, h1.revision])
        try await assertKind(await phone.sync(), "pulled")
        XCTAssertEqual(readFile(phone.root, "progress.json"), "{\"taps\":22}")
        XCTAssertEqual(readFile(phone.root, "other.txt"), "not synced")
        // the pull backed up the replaced file
        XCTAssertEqual(phone.engine.backups(phone.game, "main").count, 1)
    }

    func testAdoptWhenBytesMatch() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: false)
        let b = try Device(pc, "B", folders: false)
        writeFile(a.root, "progress.json", "same")
        writeFile(b.root, "progress.json", "same")
        try await assertKind(await a.sync(), "pushed")
        try await assertKind(await b.sync(), "adopted")
        try await assertKind(await b.sync(), "upToDate")
    }

    func makeConflict(folders: Bool) async throws -> (FakePC, Device, Device, Conflict) {
        let (pc, a, b) = try await inSync(folders: folders)
        let path = folders ? "World/level.dat" : "progress.json"
        writeFile(a.root, path, "from A, longer")
        try await assertKind(await a.sync(folders ? a.world("World") : main), "pushed")
        writeFile(b.root, path, "from B")
        let o = try await b.sync(folders ? b.world("World") : main)
        guard case .conflict(let c) = o else { XCTFail("expected conflict, got \(o)"); throw SyncError.cancelled }
        XCTAssertEqual(c.remote.device.name, "A")
        XCTAssertEqual(c.localDevice, "B")
        XCTAssertGreaterThan(c.localSize, 0)
        XCTAssertNotNil(c.localModified)
        // nothing changed on either side yet
        XCTAssertEqual(readFile(b.root, path), "from B")
        return (pc, a, b, c)
    }

    func testConflictKeepThisDevice() async throws {
        let (pc, a, b, c) = try await makeConflict(folders: false)
        try await assertKind(await b.engine.resolve(b.game, c, .keepThis), "pushed")
        let h = try head(pc)
        XCTAssertEqual(h.parent, c.remote.revision)
        XCTAssertEqual(h.pinned.map(\.revision), [c.remote.revision])
        XCTAssertEqual(h.pinned.first?.reason, "conflict")
        XCTAssertEqual(h.pinned.first?.device, "A")
        XCTAssertEqual(h.pinned.first?.size, c.remote.snapshot.size)
        try await assertKind(await a.sync(), "pulled")
        XCTAssertEqual(readFile(a.root, "progress.json"), "from B")

        // Older versions: restore the pinned revision (pull, then push it as the new head), then unpin
        try await assertKind(await b.engine.restore(b.game, main, pin: h.pinned[0]), "pushed")
        XCTAssertEqual(readFile(b.root, "progress.json"), "from A, longer")
        XCTAssertEqual(try head(pc).pinned.count, 1)
        try await b.engine.unpin(b.game, main, revision: c.remote.revision)
        XCTAssertEqual(try head(pc).pinned, [])
        try await assertKind(await a.sync(), "pulled")
        XCTAssertEqual(readFile(a.root, "progress.json"), "from A, longer")
    }

    func testConflictKeepOtherDevice() async throws {
        let (pc, _, b, c) = try await makeConflict(folders: false)
        try await assertKind(await b.engine.resolve(b.game, c, .keepOther), "pulled")
        XCTAssertEqual(readFile(b.root, "progress.json"), "from A, longer")
        XCTAssertEqual(try head(pc).revision, c.remote.revision)
        // safety backup holds B's version
        let backup = b.engine.backups(b.game, "main").first!
        let out = tempDir()
        try ZipStore.extract(backup, to: out, globs: b.game.globs)
        XCTAssertEqual(readFile(out, "progress.json"), "from B")
        try await assertKind(await b.sync(), "upToDate")
    }

    func testConflictKeepBothForWorlds() async throws {
        let (pc, a, b, c) = try await makeConflict(folders: true)
        try await assertKind(await b.engine.resolve(b.game, c, .keepBoth), "pushed")
        let copy = "World (A \(c.remote.createdAt.prefix(10)))"
        XCTAssertEqual(readFile(b.root, "World/level.dat"), "from B")
        XCTAssertEqual(readFile(b.root, copy + "/level.dat"), "from A, longer")
        // the copy is a new stream, pushed on the next sync
        try await assertEq(await b.syncAll().sorted(), ["pushed", "upToDate"])
        XCTAssertNotNil(pc.objects["worc/crow/v1/minecraft-horizon.worlds/\(streamKey(folder: copy))/head.json"])
        try await assertEq(await a.syncAll().sorted(), ["pulled", "pulled"])
        XCTAssertEqual(readFile(a.root, copy + "/level.dat"), "from A, longer")
        XCTAssertEqual(readFile(a.root, "World/level.dat"), "from B")
    }

    func testKeepBothIsRefusedForSingleStream() async throws {
        let (pc, _, b, c) = try await makeConflict(folders: false)
        do { _ = try await b.engine.resolve(b.game, c, .keepBoth); XCTFail() } catch SyncError.badConfig {}
        XCTAssertEqual(try head(pc).revision, c.remote.revision) // nothing changed
        XCTAssertEqual(readFile(b.root, "progress.json"), "from B")
    }

    func testRace412EndsInConflictAndDropsOrphan() async throws {
        let (pc, a, b) = try await inSync()
        writeFile(a.root, "progress.json", "A edit")
        writeFile(b.root, "progress.json", "B edit!")
        a.engine.hook = { point in
            guard point == "beforeHeadPut" else { return }
            a.engine.hook = nil
            try await assertKind(await b.sync(), "pushed") // B wins the race
        }
        let o = try await a.sync()
        XCTAssertEqual(kind(o), "conflict")
        let h = try head(pc)
        XCTAssertEqual(h.device.name, "B")
        XCTAssertEqual(snapshots(pc).count, 2) // first push + B's; A's orphan was deleted
        XCTAssertEqual(readFile(a.root, "progress.json"), "A edit")
    }

    func testOfflineMarksPendingAndRetriesLater() async throws {
        let (pc, a, _) = try await inSync()
        writeFile(a.root, "progress.json", "offline edit")
        pc.offline = true
        do {
            _ = try await a.sync()
            XCTFail("expected offline error")
        } catch let e as SyncError {
            XCTAssertTrue(e.isRetryable)
            XCTAssertEqual(e.description, "Offline")
        }
        XCTAssertEqual(a.engine.state(a.game, "main")?.pending, "retry")
        XCTAssertTrue(a.engine.hasLocalChanges(a.game, main))
        pc.offline = false
        try await assertKind(await a.sync(), "pushed")
        XCTAssertNil(a.engine.state(a.game, "main")?.pending)
        XCTAssertFalse(a.engine.hasLocalChanges(a.game, main))
    }

    func testInterruptedDownloadLeavesLocalIntact() async throws {
        let (_, a, b) = try await inSync()
        writeFile(a.root, "progress.json", "newer")
        try await assertKind(await a.sync(), "pushed")
        struct Killed: Error {}
        b.engine.hook = { if $0 == "afterDownload" { throw Killed() } }
        do { _ = try await b.sync(); XCTFail() } catch is Killed {}
        XCTAssertEqual(readFile(b.root, "progress.json"), "{\"taps\":1}")
        b.engine.hook = nil
        b.engine.recover(b.game)
        try await assertKind(await b.sync(), "pulled")
        XCTAssertEqual(readFile(b.root, "progress.json"), "newer")
    }

    func testInterruptedSwapRecoversAtStartup() async throws {
        let (_, a, b) = try await inSync(folders: true)
        writeFile(a.root, "World/level.dat", "lvl-2 longer")
        try await assertEq(await a.syncAll(), ["pushed"])
        struct Killed: Error {}
        b.engine.hook = { if $0 == "afterMoveOld" { throw Killed() } }
        do { _ = try await b.syncAll(); XCTFail() } catch is Killed {}
        let staging = b.root.deletingLastPathComponent().appendingPathComponent(".crow-sync")
        XCTAssertNil(readFile(b.root, "World/level.dat")) // crashed between the two renames
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("new-leftover"), withIntermediateDirectories: true)
        b.engine.hook = nil
        b.engine.recover(b.game)
        XCTAssertEqual(readFile(b.root, "World/level.dat"), "lvl-1")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        try await assertEq(await b.syncAll(), ["pulled"])
        XCTAssertEqual(readFile(b.root, "World/level.dat"), "lvl-2 longer")
    }

    func testCancellationAfterDownloadLeavesLocalIntact() async throws {
        let (_, a, b) = try await inSync()
        let before = readFile(b.root, "progress.json")
        writeFile(a.root, "progress.json", "new remote content")
        try await assertKind(await a.sync(), "pushed")
        b.engine.hook = { if $0 == "afterDownload" { withUnsafeCurrentTask { $0?.cancel() } } }
        let task = Task { try await b.sync() }
        do {
            _ = try await task.value
            XCTFail("Cancelled pull applied its snapshot")
        } catch is CancellationError {}
        XCTAssertEqual(readFile(b.root, "progress.json"), before)
    }

    func testSafetyBackupsKeepNewestThree() async throws {
        let (bucket, a, b) = try await inSync()
        for i in 1...4 {
            bucket.now += 1
            writeFile(a.root, "progress.json", String(repeating: "x", count: i + 10))
            try await assertKind(await a.sync(), "pushed")
            try await assertKind(await b.sync(), "pulled")
        }
        let backups = b.engine.backups(b.game, main.key)
        XCTAssertEqual(backups.count, 3)
        let restored = tempDir()
        try ZipStore.extract(backups[0], to: restored, globs: b.game.globs)
        XCTAssertEqual(readFile(restored, "progress.json"), String(repeating: "x", count: 13))
    }

    func testPullDoesNotFollowExistingDirectorySymlink() async throws {
        let bucket = FakePC()
        let a = try Device(bucket, "A", folders: false), b = try Device(bucket, "B", folders: false)
        func config(_ root: URL) throws -> GameConfig {
            try GameConfig(appId: "test", savesId: "save", split: "none", lock: nil, include: ["**"], exclude: [], root: root)
        }
        writeFile(a.root, "nested/data", "remote")
        _ = try await a.engine.sync(config(a.root), main)
        let outside = tempDir()
        writeFile(outside, "data", "keep")
        try FileManager.default.createDirectory(at: b.root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: b.root.appendingPathComponent("nested"), withDestinationURL: outside)
        do {
            _ = try await b.engine.sync(config(b.root), main)
            XCTFail("Pull followed a directory symlink")
        } catch SyncError.unsafeZip {}
        XCTAssertEqual(readFile(outside, "data"), "keep")
    }

    func testCorruptSnapshotIsRefused() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: false)
        let b = try Device(pc, "B", folders: false)
        writeFile(a.root, "progress.json", "good data")
        try await assertKind(await a.sync(), "pushed")
        let key = snapshots(pc)[0]
        pc.objects[key]!.data = Data(repeating: 0x41, count: pc.objects[key]!.data.count)
        do { _ = try await b.sync(); XCTFail() } catch let e as SyncError {
            guard case .corruptSnapshot = e else { return XCTFail("\(e)") }
        }
        XCTAssertNil(readFile(b.root, "progress.json"))
        XCTAssertNil(b.engine.state(b.game, "main"))
    }

    func testWorldInUseIsSkipped() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: true)
        writeFile(a.root, "World/level.dat", "lvl")
        let lock = try FileLock.tryLock(a.root.appendingPathComponent("World/session.lock"))
        XCTAssertNotNil(lock)
        try await assertEq(await a.syncAll(), ["inUse"])
        XCTAssertTrue(pc.objects.isEmpty)
        lock?.unlock()
        try await assertEq(await a.syncAll(), ["pushed"])
        let h = try head(pc, "worc/crow/v1/minecraft-horizon.worlds/\(streamKey(folder: "World"))/head.json")
        XCTAssertEqual(h.name, "World")
        XCTAssertEqual(h.snapshot.files, 1) // session.lock is excluded
    }

    func testDeletedHereAsksThenDownloadAgainOrStop() async throws {
        let (_, a, _) = try await inSync(folders: true)
        try FileManager.default.removeItem(at: a.root.appendingPathComponent("World"))
        let o = try await a.sync(a.world("World"))
        XCTAssertEqual(kind(o), "deletedHere")
        try await assertKind(await a.engine.downloadAgain(a.game, a.world("World")), "pulled")
        XCTAssertEqual(readFile(a.root, "World/level.dat"), "lvl-1")
        try FileManager.default.removeItem(at: a.root.appendingPathComponent("World"))
        try a.engine.stopSyncing(a.game, a.world("World"))
        try await assertEq(await a.syncAll(), ["ignored"])
    }

    func testGarbageCollectionKeepsThreeAndSparesYoungObjects() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: false)
        for i in 0..<4 {
            writeFile(a.root, "progress.json", String(repeating: "x", count: i + 1))
            try await assertKind(await a.sync(), "pushed")
        }
        XCTAssertEqual(snapshots(pc).count, 4) // all younger than 1 hour
        pc.now += 7200
        writeFile(a.root, "progress.json", "fifth")
        try await assertKind(await a.sync(), "pushed")
        let h = try head(pc)
        XCTAssertEqual(h.history.count, 5)
        let kept = snapshots(pc).map { String($0.split(separator: "/").last!.dropLast(4)) }
        XCTAssertEqual(Set(kept), Set(h.history.prefix(3)))
    }

    func testFileUploadAndPull() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: false)
        let b = try Device(pc, "B", folders: false)
        let big = String(repeating: "0123456789", count: 30)
        writeFile(a.root, "progress.json", big)
        try await assertKind(await a.sync(), "pushed")
        try await assertKind(await b.sync(), "pulled")
        XCTAssertEqual(readFile(b.root, "progress.json"), big)
    }

    func testFileCompleteHonoursCondition() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: false)
        let file = tempDir().appendingPathComponent("f")
        try Data(repeating: 1, count: 30).write(to: file)
        try await a.store.putFile("k", file: file, condition: .ifNoneMatchAny)
        do { try await a.store.putFile("k", file: file, condition: .ifNoneMatchAny); XCTFail() } catch SyncError.preconditionFailed(412) {}
    }

    func testDiscoversRemoteWorlds() async throws {
        let pc = FakePC()
        let a = try Device(pc, "A", folders: true)
        let b = try Device(pc, "B", folders: true)
        writeFile(a.root, "One/level.dat", "1")
        writeFile(a.root, "Two words/level.dat", "2")
        try await assertEq(await a.syncAll(), ["pushed", "pushed"])
        let streams = try await b.engine.streams(b.game)
        XCTAssertEqual(streams.count, 2)
        XCTAssertTrue(streams.allSatisfy { $0.folder.isEmpty })
        try await assertEq(await b.syncAll(), ["pulled", "pulled"])
        XCTAssertEqual(readFile(b.root, "Two words/level.dat"), "2")
    }

    func testRefusesNewerHeadFormat() async throws {
        let (pc, a, _) = try await inSync()
        var obj = try JSONSerialization.jsonObject(with: pc.objects[testHead]!.data) as! [String: Any]
        obj["format"] = 2
        pc.objects[testHead]!.data = try JSONSerialization.data(withJSONObject: obj)
        do { _ = try await a.sync(); XCTFail() } catch let e as SyncError {
            XCTAssertEqual(e.description, "Update Crow")
        }
    }

    func testRejectsTraversalWorldNameFromServer() async throws {
        let (pc, _, b) = try await inSync(folders: true)
        let key = "worc/crow/v1/minecraft-horizon.worlds/\(streamKey(folder: "World"))/head.json"
        var h = try head(pc, key)
        h.name = "../../evil"
        pc.objects[key]!.data = try h.encoded()
        try FileManager.default.removeItem(at: b.root.appendingPathComponent("World"))
        let fresh = StreamRef(key: streamKey(folder: "World"), folder: "")
        do { _ = try await b.engine.sync(b.game, fresh); XCTFail() } catch SyncError.unsafeZip {}
    }
}

final class ProbeTests: XCTestCase {
    func client(_ pc: FakePC) throws -> PCStore {
        try PCStore(endpoint: URL(string: "https://fake.example")!, token: "secret", fingerprint: "", transport: pc)
    }

    func testProbePassesAndCleansUp() async throws {
        let pc = FakePC()
        pc.objects["p/crow/v1/.probe/dev1"] = .init(data: Data("stale".utf8), etag: "\"old\"", modified: Date())
        let store: any SyncStore = try client(pc)
        let r = await store.connectionTest(prefix: "p", deviceId: "dev1")
        XCTAssertEqual(r, .ok)
        XCTAssertTrue(pc.objects.isEmpty)
        XCTAssertTrue(pc.log.contains("PUT p/crow/v1/.probe/dev1"))
    }

    func testProbeRefusesStorageWithoutConditionalWrites() async throws {
        let pc = FakePC()
        pc.ignoreConditions = true
        guard case .unsupported = try await client(pc).connectionTest(prefix: "", deviceId: "d") else { return XCTFail() }
        XCTAssertTrue(pc.objects.isEmpty)
    }

    func testProbeReportsBadKeyAndOffline() async throws {
        let pc = FakePC()
        pc.forbidden = true
        let r1 = try await client(pc).connectionTest(prefix: "", deviceId: "d")
        XCTAssertEqual(r1, .failed(.forbidden))
        pc.forbidden = false
        pc.offline = true
        guard case .failed(.network) = try await client(pc).connectionTest(prefix: "", deviceId: "d") else { return XCTFail() }
    }

    func testListsObjectsAndPrefixes() async throws {
        let pc = FakePC()
        for i in 0..<5 { pc.objects["a/\(i)"] = .init(data: Data(), etag: "\"e\"", modified: Date()) }
        pc.objects["a/sub/x"] = .init(data: Data(), etag: "\"e\"", modified: Date())
        let r = try await client(pc).list(prefix: "a/", delimiter: "/")
        XCTAssertEqual(r.objects.map(\.key), ["a/0", "a/1", "a/2", "a/3", "a/4"])
        XCTAssertEqual(r.commonPrefixes, ["a/sub/"])
        XCTAssertNotNil(r.objects.first?.lastModified)
    }
}
