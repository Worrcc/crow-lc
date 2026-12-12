import SwiftUI
import UniformTypeIdentifiers
import CrowSyncCore
import Compression

/// Where the built-in emulator keeps ROMs (copied in by the user) and saves.
enum CrowEmuStorage {
    static var baseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Crow", isDirectory: true)
    }
    static var romsDir: URL { baseDir.appendingPathComponent("Roms", isDirectory: true) }
    static var savesDir: URL { baseDir.appendingPathComponent("Saves", isDirectory: true) }

    /// Every ROM saved in Roms/, by title.
    static func library() -> [CrowEmuGame] {
        let files = (try? FileManager.default.contentsOfDirectory(at: romsDir, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { CrowEmuGame(romURL: $0) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Removes a ROM and its saves.
    static func delete(_ game: CrowEmuGame) {
        for url in [game.romURL, game.batteryURL, game.stateURL] { try? FileManager.default.removeItem(at: url) }
    }

    static let supportedMessage = "Pick a .gba, .agb, .gb, .dmg, .gbc, .cgb, .nes, .sfc, .smc, .n64, .z64, .v64, .nds or a .zip containing one."

    /// Copies a picked file into Roms/ (extracting it first if it is a .zip), replacing a file of the same name.
    static func importROM(from picked: URL) throws -> CrowEmuGame {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        try fm.createDirectory(at: romsDir, withIntermediateDirectories: true)
        let size = (try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

        if picked.pathExtension.lowercased() == "zip" {
            guard size <= 600 * 1024 * 1024 else { throw CrowEmuError.failed("This zip file is too big.") }
            let data = try Data(contentsOf: picked, options: .mappedIfSafe)
            guard let rom = try CrowZip.firstEntry(in: data, where: { CrowEmuSystem(fileName: $0) != nil },
                                                   maxSize: { (CrowEmuSystem(fileName: $0) == .nds ? 512 : 64) * 1024 * 1024 })
            else { throw CrowEmuError.failed("No ROM found in this zip. " + supportedMessage) }
            let dest = romsDir.appendingPathComponent(rom.name)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try rom.data.write(to: dest)
            guard let game = CrowEmuGame(romURL: dest) else { throw CrowEmuError.notARom }
            return game
        }

        let name = picked.lastPathComponent
        guard let system = CrowEmuSystem(fileName: name) else { throw CrowEmuError.failed(supportedMessage) }
        let maxSize = (system == .nds ? 512 : 64) * 1024 * 1024
        guard size <= maxSize else { throw CrowEmuError.failed("This ROM file is too big.") }
        let dest = romsDir.appendingPathComponent(name)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.copyItem(at: picked, to: dest)
        guard let game = CrowEmuGame(romURL: dest) else { throw CrowEmuError.notARom }
        return game
    }
}

/// Minimal zip reader: stored and deflated entries only (no encryption, no zip64).
enum CrowZip {
    /// The first file entry whose base name satisfies `accept`, inflated. Nil if none match.
    static func firstEntry(in z: Data, where accept: (String) -> Bool, maxSize: (String) -> Int) throws -> (name: String, data: Data)? {
        let bad = CrowEmuError.failed("This zip file is damaged or unsupported.")
        func u16(_ o: Int) -> Int { Int(z[z.startIndex + o]) | Int(z[z.startIndex + o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard z.count >= 22 else { throw bad }
        var eocd = -1
        var i = z.count - 22
        while i >= max(0, z.count - 22 - 65535) { if u32(i) == 0x06054b50 { eocd = i; break }; i -= 1 }
        guard eocd >= 0 else { throw bad }
        var p = u32(eocd + 16)
        for _ in 0..<u16(eocd + 10) {
            guard p + 46 <= z.count, u32(p) == 0x02014b50 else { throw bad }
            let flags = u16(p + 8), method = u16(p + 10)
            let csize = u32(p + 20), usize = u32(p + 24)
            let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
            guard p + 46 + nlen <= z.count else { throw bad }
            let full = String(decoding: z[(z.startIndex + p + 46)..<(z.startIndex + p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen
            let base = (full as NSString).lastPathComponent
            guard !full.hasSuffix("/"), !full.hasPrefix("__MACOSX"), !base.hasPrefix("."), accept(base) else { continue }
            guard flags & 1 == 0 else { throw CrowEmuError.failed("Password-protected zips are not supported.") }
            guard usize <= maxSize(base) else { throw CrowEmuError.failed("This ROM file is too big.") }
            guard local + 30 <= z.count, u32(local) == 0x04034b50 else { throw bad }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + csize <= z.count else { throw bad }
            let raw = z.subdata(in: (z.startIndex + start)..<(z.startIndex + start + csize))
            switch method {
            case 0: return (base, raw)
            case 8 where usize > 0 && csize > 0:
                var out = Data(count: usize)
                let n = out.withUnsafeMutableBytes { o in raw.withUnsafeBytes { r in
                    compression_decode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, usize,
                                              r.bindMemory(to: UInt8.self).baseAddress!, csize, nil, COMPRESSION_ZLIB) } }
                guard n == usize else { throw bad }
                return (base, out)
            default: throw CrowEmuError.failed("Unsupported zip compression.")
            }
        }
        return nil
    }
}

/// A ROM in Roms/ and the save files that go with it (named after the ROM file).
struct CrowEmuGame: Identifiable {
    let romURL: URL
    let system: CrowEmuSystem

    init?(romURL: URL) {
        guard let system = CrowEmuSystem(fileName: romURL.lastPathComponent) else { return nil }
        self.romURL = romURL
        self.system = system
    }

    var id: String { romURL.path }
    var title: String { romURL.deletingPathExtension().lastPathComponent }
    var batteryURL: URL { CrowEmuStorage.savesDir.appendingPathComponent(title + ".sav") }
    var stateURL: URL { CrowEmuStorage.savesDir.appendingPathComponent(title + ".state1") }
}

/// Adds the ROM play flow: file picker, copy into Roms/, then the full-screen player.
/// Each presenter sits on its own background view so iOS 15 doesn't drop one of them.
struct CrowEmuLauncher: ViewModifier {
    @Binding var picking: Bool
    @Binding var game: CrowEmuGame?
    /// Called after a picked ROM is saved, so the library list refreshes.
    var onImported: () -> Void = {}
    @State private var errorText: String?

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear.fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
                    switch result {
                    case .success(let url):
                        do { game = try CrowEmuStorage.importROM(from: url); onImported() } catch { errorText = error.localizedDescription }
                    case .failure(let error):
                        errorText = error.localizedDescription
                    }
                }
            )
            .background(
                Color.clear.fullScreenCover(item: $game) { game in
                    CrowEmuView(game: game).environment(\.colorScheme, .dark)
                }
            )
            .background(
                Color.clear.alert("Can't open this ROM", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                    Button("OK") {}
                } message: {
                    Text(errorText ?? "")
                }
            )
    }
}
