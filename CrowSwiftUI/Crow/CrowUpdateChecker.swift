import SwiftUI

/// Compares the installed build with the newest one in the published SideStore source.
@MainActor
final class CrowUpdateChecker: ObservableObject {
    static let shared = CrowUpdateChecker()
    static let sourceURL = URL(string: "https://raw.githubusercontent.com/Worrcc/crow-lc/main/source.json")!
    private static let dismissedKey = "crow.dismissedUpdate"
    private static let lastCheckKey = "crow.lastUpdateCheck"

    @Published private(set) var latest: String?
    @Published private(set) var downloadURL: URL?
    @Published private(set) var checking = false
    @Published private var dismissed = UserDefaults.standard.string(forKey: CrowUpdateChecker.dismissedKey)

    var installed: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    /// Only CI builds (x.y.z.run) can be compared; a local build with fewer segments never shows an update.
    var hasUpdate: Bool {
        guard let latest, installed.split(separator: ".").count >= 4 else { return false }
        return Self.isNewer(latest, than: installed)
    }
    var showNotice: Bool { hasUpdate && dismissed != latest }

    func dismiss() {
        dismissed = latest
        UserDefaults.standard.set(latest, forKey: Self.dismissedKey)
    }

    /// `force` skips the 6 hour throttle (the "Check now" button).
    func check(force: Bool = false) async {
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        if !force, Date().timeIntervalSince1970 - last < 6 * 3600 { return }
        checking = true
        defer { checking = false }
        var req = URLRequest(url: Self.sourceURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let app = (json["apps"] as? [[String: Any]])?.first,
              let v = (app["versions"] as? [[String: Any]])?.first,
              let version = v["version"] as? String else { return } // offline or bad JSON: stay quiet
        latest = version
        downloadURL = (v["downloadURL"] as? String).flatMap(URL.init(string:))
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}
