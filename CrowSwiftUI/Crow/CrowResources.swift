import Foundation

/// Game resource files (for example Horizon's prepared 26.3 folder) saved once per profile.
/// Layout: <group>/CrowResources/<bundleID>/<profile id>/<gameID>/...
/// Every container of the profile sees the same files through `Documents/.crow-resources`, a link
/// refreshed at launch, so a game reads `<its Documents>/.crow-resources/<gameID>/` and does not care which
/// instance it runs in. The link also works from the multitask extension because the store lives in the
/// app group, not in Crow's own Documents.
enum CrowResources {
    /// Name of the link inside a container's Documents.
    static let linkName = ".crow-resources"

    static func root(bundleID: String, profileID: String) -> URL {
        LCPath.lcGroupDocPath
            .appendingPathComponent("CrowResources", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent(profileID, isDirectory: true)
    }

    /// Folder holding a game's resources for the profile, or nil when none is saved.
    static func url(gameID: String, bundleID: String, profileID: String) -> URL? {
        let dir = root(bundleID: bundleID, profileID: profileID).appendingPathComponent(gameID, isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    /// Saves `source` as the game's resources for the profile, replacing any earlier copy.
    /// The new copy is complete before the old one is touched, and `source` is never modified.
    static func save(gameID: String, from source: URL, bundleID: String, profileID: String) throws {
        let fm = FileManager.default
        let parent = root(bundleID: bundleID, profileID: profileID)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let dest = parent.appendingPathComponent(gameID, isDirectory: true)
        let staging = parent.appendingPathComponent(".\(gameID).new", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.copyItem(at: source, to: staging)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: dest)
        }
    }

    /// Points `container/Documents/.crow-resources` at the profile's store (no-op when nothing is saved).
    static func link(into container: URL, bundleID: String, profileID: String) {
        let fm = FileManager.default
        let target = root(bundleID: bundleID, profileID: profileID)
        guard fm.fileExists(atPath: target.path) else { return }
        let docs = container.appendingPathComponent("Documents", isDirectory: true)
        let link = docs.appendingPathComponent(linkName)
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        if let current = try? fm.destinationOfSymbolicLink(atPath: link.path), current == target.path { return }
        try? fm.removeItem(at: link)
        try? fm.createSymbolicLink(at: link, withDestinationURL: target)
    }
}
