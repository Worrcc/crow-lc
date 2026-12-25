import Foundation
import Security
import SwiftUI
import UIKit

struct MinecraftStored: Codable {
    var name: String
    var uuid: String
    var xuid: String?
    var refresh_token: String
    var minecraft_token: String
    var minecraft_expires_at: UInt64

    enum CodingKeys: String, CodingKey {
        case name, uuid, xuid, refresh_token, minecraft_token, minecraft_expires_at
    }

    func toJSON() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
final class MinecraftAccount: ObservableObject {
    /// One instance: leaving the screen mid-sign-in must not lose the code or the result.
    static let shared = MinecraftAccount()
    static let handOffErrorKey = "crow.minecraft.handOffError"
    @Published private(set) var stored: MinecraftStored?
    @Published private(set) var userCode: String?
    @Published private(set) var verificationURI = "https://www.microsoft.com/link"
    @Published private(set) var expiry: Date?
    @Published private(set) var isSigningIn = false
    @Published var errorMessage: String?

    private let ownService = "com.kdt.livecontainer.crow.minecraft"
    private let account = "microsoft-account"
    private let pendingService = "com.kdt.livecontainer.crow.minecraft.pending"
    private var signInTask: Task<Void, Never>?
    private var clientID: String {
        if let override = UserDefaults.standard.string(forKey: "CrowMinecraftClientID")?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        return "27281149-ec36-4f57-9529-19e00ba64886"
    }

    private init() {
        stored = read(service: ownService, accessGroup: nil)
        // iOS may kill Crow while the user approves in the browser: pick the same code back up
        if let data = readData(service: pendingService, accessGroup: nil),
           let device = try? JSONDecoder().decode(DeviceCode.self, from: data), Date() < device.expiry {
            start(resuming: device)
        }
    }

    func signIn() { start(resuming: nil) }

    private func start(resuming pending: DeviceCode?) {
        guard !isSigningIn else { return }
        errorMessage = nil
        isSigningIn = true
        signInTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isSigningIn = false
                self.userCode = nil
                self.expiry = nil
                self.signInTask = nil
                self.delete(service: self.pendingService, accessGroup: nil)
            }
            do {
                let device: DeviceCode
                if let pending {
                    device = pending
                } else {
                    device = try await self.requestDeviceCode()
                    if let data = try? JSONEncoder().encode(device) {
                        self.upsert(service: self.pendingService, accessGroup: nil, data: data)
                    }
                }
                self.userCode = device.userCode
                self.verificationURI = device.verificationURI
                self.expiry = device.expiry
                let tokens = try await self.poll(device)
                let account = try await self.retrying { try await self.minecraftAccount(accessToken: tokens.access, refreshToken: tokens.refresh) }
                try Task.checkCancellation()
                self.stored = account
                self.saveOwn(account)
                self.syncToHorizon()
            } catch is CancellationError {
                self.errorMessage = "Sign-in cancelled."
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancel() {
        signInTask?.cancel()
    }

    func refreshIfNeeded() async {
        guard let current = stored, current.minecraft_expires_at <= UInt64(Date().timeIntervalSince1970) + 3600 else { return }
        do {
            let tokens = try await requestRefresh(refreshToken: current.refresh_token)
            let fresh = try await minecraftAccount(accessToken: tokens.access, refreshToken: tokens.refresh)
            stored = fresh
            saveOwn(fresh)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func syncToHorizon() {
        for group in horizonGroups() { handOff(group: group) }
    }

    /// Called right before Horizon launches, with the container it is about to run in.
    func handOff(to container: LCContainer) {
        guard let group = keychainGroup(of: container) else { return }
        handOff(group: group)
    }

    private func handOff(group: String?) {
        guard let current = stored else { return }
        // Horizon renews tokens itself: never replace a newer record of the same account with an older one
        if let theirs = read(service: "dev.horizon.ios", accessGroup: group), theirs.uuid == current.uuid,
           theirs.minecraft_expires_at > current.minecraft_expires_at {
            stored = theirs
            saveOwn(theirs)
            return
        }
        guard let data = try? JSONEncoder().encode(current) else { return }
        let status = upsert(service: "dev.horizon.ios", accessGroup: group, data: data)
        if status != errSecSuccess {
            errorMessage = "Signed in, but the account could not be handed to Horizon (keychain error \(status))."
            // Play replaces this process, so keep it for the next launch as well
            UserDefaults.standard.set(errorMessage, forKey: Self.handOffErrorKey)
            CrowStore.shared.message = errorMessage
        }
    }

    private func retrying<T>(_ work: () async throws -> T) async throws -> T {
        for _ in 0..<2 {
            do { return try await work() }
            catch is CancellationError { throw CancellationError() }
            catch { try await Task.sleep(nanoseconds: 3_000_000_000) }
        }
        return try await work()
    }

    func signOut() {
        signInTask?.cancel()
        stored = nil
        errorMessage = nil
        delete(service: ownService, accessGroup: nil)
        let groups = horizonGroups()
        for group in groups {
            delete(service: "dev.horizon.ios", accessGroup: group)
        }
        if groups.isEmpty {
            delete(service: "dev.horizon.ios", accessGroup: nil)
        }
    }

    private var microsoftBase: String { "https://login.microsoftonline.com/consumers/oauth2/v2.0" }
    private var minecraftBase: String { "https://api.minecraftservices.com" }
    private let scope = "XboxLive.signin offline_access"

    private struct DeviceCode: Codable {
        let userCode: String
        let deviceCode: String
        let verificationURI: String
        let interval: UInt64
        let expiry: Date
    }
    private struct MicrosoftTokens {
        let access: String
        let refresh: String
    }

    private func requestDeviceCode() async throws -> DeviceCode {
        let (status, json) = try await send(url: "\(microsoftBase)/devicecode", form: [
            ("client_id", clientID), ("scope", scope)
        ], service: "Microsoft")
        guard status == 200, let userCode = json["user_code"] as? String,
              let deviceCode = json["device_code"] as? String else { throw oauthError(json) }
        let interval = max(1, json["interval"] as? UInt64 ?? 5)
        let expires = json["expires_in"] as? UInt64 ?? 900
        return DeviceCode(userCode: userCode, deviceCode: deviceCode,
                          verificationURI: json["verification_uri"] as? String ?? "https://www.microsoft.com/link",
                          interval: interval, expiry: Date().addingTimeInterval(TimeInterval(expires)))
    }

    private func poll(_ device: DeviceCode) async throws -> MicrosoftTokens {
        var interval = device.interval
        while true {
            try Task.checkCancellation()
            guard Date() < device.expiry else { throw NSError(domain: "MinecraftAccount", code: 1, userInfo: [NSLocalizedDescriptionKey: "The sign-in code expired. Start again."]) }
            try await Task.sleep(nanoseconds: interval * 1_000_000_000)
            try Task.checkCancellation()
            // iOS suspends Crow while the user approves in the browser, which kills the request in
            // flight: a network error here is not a failed sign-in, so keep polling until the code expires.
            let status: Int, json: [String: Any]
            do {
                (status, json) = try await send(url: "\(microsoftBase)/token", form: [
                    ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                    ("client_id", clientID), ("device_code", device.deviceCode)
                ], service: "Microsoft")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            // a busy server is not a failed sign-in either
            if status == 429 || status >= 500 { continue }
            switch json["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            default: return try microsoftTokens(status: status, json: json)
            }
        }
    }

    private func requestRefresh(refreshToken: String) async throws -> MicrosoftTokens {
        let (status, json) = try await send(url: "\(microsoftBase)/token", form: [
            ("grant_type", "refresh_token"), ("client_id", clientID),
            ("refresh_token", refreshToken), ("scope", scope)
        ], service: "Microsoft")
        return try microsoftTokens(status: status, json: json)
    }

    private func microsoftTokens(status: Int, json: [String: Any]) throws -> MicrosoftTokens {
        guard status == 200, let access = json["access_token"] as? String,
              let refresh = json["refresh_token"] as? String else { throw oauthError(json) }
        return MicrosoftTokens(access: access, refresh: refresh)
    }

    private func minecraftAccount(accessToken: String, refreshToken: String) async throws -> MinecraftStored {
        let (xblStatus, xbl) = try await send(url: "https://user.auth.xboxlive.com/user/authenticate", json: [
            "Properties": ["AuthMethod": "RPS", "SiteName": "user.auth.xboxlive.com", "RpsTicket": "d=\(accessToken)"],
            "RelyingParty": "http://auth.xboxlive.com", "TokenType": "JWT"
        ], service: "Xbox Live")
        guard xblStatus == 200, let xblToken = xbl["Token"] as? String else {
            throw message("Xbox Live refused the sign-in (HTTP \(xblStatus)).")
        }
        let (xstsStatus, xsts) = try await send(url: "https://xsts.auth.xboxlive.com/xsts/authorize", json: [
            "Properties": ["SandboxId": "RETAIL", "UserTokens": [xblToken]],
            "RelyingParty": "rp://api.minecraftservices.com/", "TokenType": "JWT"
        ], service: "Xbox Live")
        if let code = xsts["XErr"] as? UInt64 { throw message(xstsError(code)) }
        let claims = ((xsts["DisplayClaims"] as? [String: Any])?["xui"] as? [[String: Any]])?.first
        guard xstsStatus == 200, let xstsToken = xsts["Token"] as? String,
              let uhs = claims?["uhs"] as? String else { throw message("Xbox Live refused the sign-in (HTTP \(xstsStatus)).") }
        let (mcStatus, mc) = try await send(url: "\(minecraftBase)/authentication/login_with_xbox", json: [
            "identityToken": "XBL3.0 x=\(uhs);\(xstsToken)"
        ], service: "the Minecraft services")
        guard mcStatus == 200, let token = mc["access_token"] as? String else {
            if mcStatus == 403 { throw message("The Minecraft services refused this build's app registration: it is not approved by Mojang yet.") }
            if mcStatus == 429 { throw message("Too many sign-ins in a short time. Wait a minute and try again.") }
            throw message("The Minecraft services refused the sign-in (HTTP \(mcStatus): \(mc["errorMessage"] as? String ?? mc["error"] as? String ?? "no detail")).")
        }
        let expiresIn = mc["expires_in"] as? UInt64 ?? 86400
        let minecraftExpiry = UInt64(Date().timeIntervalSince1970) + expiresIn
        let (ownershipStatus, ownership) = try await send(url: "\(minecraftBase)/entitlements/mcstore", bearer: token, service: "the Minecraft services")
        guard ownershipStatus == 200 else { throw message("Could not check which games this account owns.") }
        let items = ownership["items"] as? [[String: Any]] ?? []
        guard items.contains(where: { ["game_minecraft", "product_minecraft"].contains($0["name"] as? String ?? "") }) else {
            throw message("This account doesn't own Minecraft: Java Edition.")
        }
        let (profileStatus, profile) = try await send(url: "\(minecraftBase)/minecraft/profile", bearer: token, service: "the Minecraft services")
        if profileStatus == 404 { throw message("This account has no Minecraft profile yet: play once with the official launcher to create one.") }
        guard let rawUUID = profile["id"] as? String, let name = profile["name"] as? String else {
            throw message("Could not read the Minecraft profile.")
        }
        return MinecraftStored(name: name, uuid: rawUUID.replacingOccurrences(of: "-", with: "").lowercased(),
                               xuid: claims?["xid"] as? String, refresh_token: refreshToken,
                               minecraft_token: token, minecraft_expires_at: minecraftExpiry)
    }

    private func send(url: String, form: [(String, String)], service: String) async throws -> (Int, [String: Any]) {
        var components = URLComponents()
        components.queryItems = form.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let encoded = components.percentEncodedQuery?.replacingOccurrences(of: "%20", with: "+"),
              let body = encoded.data(using: .utf8), let target = URL(string: url) else { throw message("Could not reach \(service). Check your internet connection.") }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await send(request, service: service)
    }

    private func send(url: String, json: [String: Any], service: String) async throws -> (Int, [String: Any]) {
        guard let target = URL(string: url) else { throw message("Could not reach \(service). Check your internet connection.") }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request, service: service)
    }

    private func send(url: String, bearer: String, service: String) async throws -> (Int, [String: Any]) {
        guard let target = URL(string: url) else { throw message("Could not reach \(service). Check your internet connection.") }
        var request = URLRequest(url: target)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return try await send(request, service: service)
    }

    private func send(_ request: URLRequest, service: String) async throws -> (Int, [String: Any]) {
        do {
            var request = request
            request.timeoutInterval = 20
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
            request.setValue("horizon/\(version)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, json)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw message("Could not reach \(service). Check your internet connection.")
        }
    }

    private func oauthError(_ json: [String: Any]) -> Error {
        let text: String
        switch json["error"] as? String {
        case "authorization_declined": text = "Sign-in was declined in the browser."
        case "expired_token": text = "The sign-in code expired. Start again."
        case "bad_verification_code": text = "The sign-in code was not recognised. Start again."
        case "invalid_grant": text = "Your Microsoft sign-in expired. Sign in again."
        case "invalid_client", "unauthorized_client": text = "Microsoft refused this build's app registration (client ID)."
        case let other?: text = "Microsoft sign-in failed (\(other))."
        default: text = "Microsoft sign-in failed."
        }
        return message(text)
    }

    private func xstsError(_ code: UInt64) -> String {
        switch code {
        case 2148916233: return "This Microsoft account has no Xbox profile yet. Sign in once at xbox.com to create one, then try again."
        case 2148916235: return "Xbox Live is not available in your country or region."
        case 2148916236, 2148916237: return "This account needs adult verification on xbox.com before it can play."
        case 2148916238: return "This is a child account: an adult has to add it to a Microsoft family first."
        default: return "Xbox Live refused the sign-in (error \(code))."
        }
    }

    private func message(_ text: String) -> NSError {
        NSError(domain: "MinecraftAccount", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private func read(service: String, accessGroup: String?) -> MinecraftStored? {
        guard let data = readData(service: service, accessGroup: accessGroup) else { return nil }
        return try? JSONDecoder().decode(MinecraftStored.self, from: data)
    }

    private func readData(service: String, accessGroup: String?) -> Data? {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func saveOwn(_ stored: MinecraftStored) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        upsert(service: ownService, accessGroup: nil, data: data)
    }

    @discardableResult
    private func upsert(service: String, accessGroup: String?, data: Data) -> OSStatus {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        var attributes: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                         kSecAttrService as String: service, kSecAttrAccount as String: account,
                                         kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            attributes[kSecAttrAccessGroup as String] = accessGroup
        }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        return status == errSecItemNotFound ? SecItemAdd(attributes as CFDictionary, nil) : status
    }

    private func delete(service: String, accessGroup: String?) {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        SecItemDelete(query as CFDictionary)
    }

    private func horizonGroups() -> [String] {
        guard let app = DataManager.shared.model.apps.first(where: { $0.appInfo.bundleIdentifier() == "io.github.worrcc.horizon" }) else { return [] }
        var containers = app.uiContainers
        if let selected = app.uiSelectedContainer, !containers.contains(where: { $0 === selected }) { containers.append(selected) }
        return Array(Set(containers.compactMap { self.keychainGroup(of: $0) }))
    }

    private func keychainGroup(of container: LCContainer) -> String? {
        guard container.keychainGroupId >= 0, let teamID = LCSharedUtils.teamIdentifier() else { return nil }
        let suffix = container.keychainGroupId == 0 ? "com.kdt.livecontainer.shared" : "com.kdt.livecontainer.shared.\(container.keychainGroupId)"
        return "\(teamID).\(suffix)"
    }
}

struct MinecraftAccountSection: View {
    @ObservedObject private var account = MinecraftAccount.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            if let stored = account.stored {
                HStack { Text("Name"); Spacer(); Text(stored.name) }
                HStack { Text("UUID"); Spacer(); Text(stored.uuid) }
                Button("Sign out", role: .destructive) { account.signOut() }
            } else {
                Button("Sign in with Microsoft") { account.signIn() }
                if account.isSigningIn {
                    if let code = account.userCode {
                        Text(code).font(.system(size: 28, design: .monospaced))
                        Button("Copy code") { UIPasteboard.general.string = code }
                    }
                    Button("Open microsoft.com/link") {
                        if let url = URL(string: account.verificationURI) { openURL(url) }
                    }
                    ProgressView()
                    Button("Cancel") { account.cancel() }
                }
            }
            if let error = account.errorMessage {
                Text(error).foregroundColor(.red)
            }
        } header: {
            Text("Minecraft account")
        }
        .task {
            await account.refreshIfNeeded()
            account.syncToHorizon()
        }
    }
}

#if DEBUG
func minecraftStoredRoundTripSelfCheck() {
    let stored = MinecraftStored(name: "Test", uuid: "0123456789abcdef", xuid: "xuid-test",
                                 refresh_token: "rt-test", minecraft_token: "mc-test", minecraft_expires_at: 123)
    guard let text = stored.toJSON(), let data = text.data(using: .utf8),
          let decoded = try? JSONDecoder().decode(MinecraftStored.self, from: data),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { assertionFailure("MinecraftStored round trip failed"); return }
    assert(decoded.name == stored.name && decoded.uuid == stored.uuid && decoded.xuid == stored.xuid)
    assert(decoded.refresh_token == stored.refresh_token && decoded.minecraft_token == stored.minecraft_token)
    assert(decoded.minecraft_expires_at == stored.minecraft_expires_at)
    assert(Set(object.keys) == Set(["name", "uuid", "xuid", "refresh_token", "minecraft_token", "minecraft_expires_at"]))
}
#endif

struct MinecraftAccountScreen: View {
    var body: some View {
        Form { MinecraftAccountSection() }
            .navigationTitle("Minecraft account")
    }
}
