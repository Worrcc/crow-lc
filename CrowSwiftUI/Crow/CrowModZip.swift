import Foundation
import Compression

/// Safe importer for ZIP files that contain Horizon `.hmod` packages.
///
/// This mirrors Horizon's own modpack import: every `.hmod` entry is installed flat into the
/// mods folder, archive paths are never used as destinations, and hidden/Mac metadata and
/// symlinks are ignored. Files are staged first so a damaged archive cannot leave half a mod
/// behind.
enum CrowModZip {
    enum ImportError: LocalizedError {
        case damaged
        case encrypted(String)
        case unsupported(String)
        case tooLarge(String)
        case noMods
        case javaModpack

        var errorDescription: String? {
            switch self {
            case .damaged:
                return "This zip file is damaged or unsupported."
            case .encrypted(let name):
                return "\(name) is password-protected; protected zips are not supported."
            case .unsupported(let name):
                return "\(name) uses an unsupported compression method."
            case .tooLarge(let name):
                return "\(name) is too large to import."
            case .noMods:
                return "No Horizon mods (.hmod or .hnmod) found in this zip."
            case .javaModpack:
                return "This looks like a Java modpack. Horizon uses .hmod files; Java mods can't run."
            }
        }
    }

    private struct Candidate {
        let name: String
        let size: Int
        let compressedSize: Int
        let method: Int
        let local: Int
    }

    private static let maxEntries = 512
    private static let maxFileSize = 256 * 1024 * 1024
    private static let maxTotalSize = 2 * 1024 * 1024 * 1024
    private static let maxRatio = 1000

    /// Installs every `.hmod` or `.hnmod` in `zip` into `dir`, flattened to its file name.
    /// Returns the installed names, or throws without changing `dir`.
    static func installMods(from zip: Data, into dir: URL) throws -> [String] {
        let found = try scan(zip)
        let fm = FileManager.default
        let staging = dir.appendingPathComponent(".crow-zip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        var staged: [(name: String, file: URL)] = []
        for c in found {
            let bytes = try read(c, from: zip)
            let temp = staging.appendingPathComponent(UUID().uuidString)
            try bytes.write(to: temp)
            staged.append((c.name, temp))
        }
        // Every entry decoded; only now touch the mods folder, so a bad zip changes nothing.
        for item in staged {
            remove(item.name, in: dir)
            try fm.moveItem(at: item.file, to: dir.appendingPathComponent(item.name))
        }
        return staged.map { $0.name }
    }

    /// Removes both the enabled and disabled copies of a mod.
    private static func remove(_ name: String, in dir: URL) {
        let fm = FileManager.default
        for suffix in ["", CrowMods.disabledSuffix] {
            let url = dir.appendingPathComponent(name + suffix)
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        }
    }

    // MARK: - ZIP parsing

    private static func u16(_ z: Data, _ o: Int) -> Int {
        guard o >= 0, o + 2 <= z.count else { return 0 }
        return Int(z[z.startIndex + o]) | Int(z[z.startIndex + o + 1]) << 8
    }

    private static func u32(_ z: Data, _ o: Int) -> Int {
        guard o >= 0, o + 4 <= z.count else { return 0 }
        return u16(z, o) | u16(z, o + 2) << 16
    }

    private static func scan(_ z: Data) throws -> [Candidate] {
        let bad = ImportError.damaged
        guard z.count >= 22 else { throw bad }
        var eocd = -1
        var i = z.count - 22
        let floor = max(0, z.count - 22 - 65_535)
        while i >= floor {
            if u32(z, i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw bad }

        let count = u16(z, eocd + 10)
        var p = u32(z, eocd + 16)
        var found: [Candidate] = []
        var total = 0
        var sawJava = false

        for _ in 0..<count {
            guard p >= 0, p + 46 <= z.count, u32(z, p) == 0x02014b50 else { throw bad }
            let flags = u16(z, p + 8)
            let method = u16(z, p + 10)
            let csize = u32(z, p + 20)
            let usize = u32(z, p + 24)
            let nlen = u16(z, p + 28)
            let elen = u16(z, p + 30)
            let clen = u16(z, p + 32)
            let attrs = u32(z, p + 38)
            let local = u32(z, p + 42)
            guard p + 46 + nlen + elen + clen <= z.count else { throw bad }
            let path = String(decoding: z[(z.startIndex + p + 46)..<(z.startIndex + p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen

            // Directory, hidden and Mac metadata entries are never mods.
            if path.hasSuffix("/") { continue }
            let parts = path.components(separatedBy: CharacterSet(charactersIn: "/\\"))
            if parts.contains(where: { $0 == "__MACOSX" || ($0.hasPrefix(".") && $0 != "..") }) { continue }
            // Symlinks are labels only; never follow them.
            let mode = (attrs >> 16) & 0xFFFF
            if (mode & 0xF000) == 0xA000 { continue }

            let name = parts.last ?? ""
            guard !name.isEmpty, !name.hasPrefix(".") else { continue }
            let lower = name.lowercased()
            if lower.hasSuffix(".jar") || name == "modrinth.index.json" || name == "manifest.json" { sawJava = true }
            guard lower.hasSuffix(".hmod") || lower.hasSuffix(".hnmod") else { continue }

            guard flags & 1 == 0 else { throw ImportError.encrypted(name) }
            guard method == 0 || method == 8 else { throw ImportError.unsupported(name) }
            guard usize > 0, usize <= maxFileSize, csize > 0, csize <= maxFileSize else {
                throw ImportError.tooLarge(name)
            }
            guard usize <= csize * maxRatio else { throw ImportError.tooLarge(name) }
            total += usize
            guard total <= maxTotalSize, found.count < maxEntries else { throw ImportError.tooLarge(name) }
            found.append(Candidate(name: name, size: usize, compressedSize: csize, method: method, local: local))
        }

        if found.isEmpty, sawJava { throw ImportError.javaModpack }
        return found
    }

    private static func read(_ c: Candidate, from z: Data) throws -> Data {
        let bad = ImportError.damaged
        guard c.local + 30 <= z.count, u32(z, c.local) == 0x04034b50 else { throw bad }
        let start = c.local + 30 + u16(z, c.local + 26) + u16(z, c.local + 28)
        guard start >= 0, start + c.compressedSize <= z.count else { throw bad }
        let raw = z.subdata(in: (z.startIndex + start)..<(z.startIndex + start + c.compressedSize))
        if c.method == 0 { return raw }
        guard let out = inflate(raw, expected: c.size) else { throw bad }
        return out
    }

    /// libcompression's zlib decoder wants a wrapper; ZIP entries are raw DEFLATE. Try both.
    private static func inflate(_ raw: Data, expected: Int) -> Data? {
        func decode(_ input: Data) -> Data? {
            var out = Data(count: expected)
            let n = out.withUnsafeMutableBytes { o in input.withUnsafeBytes { r in
                compression_decode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, expected,
                                          r.bindMemory(to: UInt8.self).baseAddress!, input.count,
                                          nil, COMPRESSION_ZLIB)
            } }
            return n == expected ? out : nil
        }
        if let out = decode(raw) { return out }
        var wrapped = Data([0x78, 0x9C])
        wrapped.append(raw)
        return decode(wrapped)
    }
}
