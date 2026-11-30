import SwiftUI
import UniformTypeIdentifiers

struct CrowMod: Identifiable, Equatable {
    /// Base filename without the ".disabled" suffix; this is the mod's identity.
    let name: String
    let enabled: Bool
    let size: Int64
    var id: String { name }
}

/// A saved, named set of enabled mods for one app. Mod files stay where they are; applying a setup just toggles them.
struct CrowModSetup: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var mods: [String]
}

enum CrowModSetups {
    static let key = "crow.modSetups"
    private static func draftKey(_ bundleID: String, _ containerID: String) -> String {
        "crow.modSetupDraft.\(bundleID).\(containerID)"
    }

    static func load(bundleID: String) -> [CrowModSetup] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: [CrowModSetup]].self, from: data) else { return [] }
        return all[bundleID] ?? []
    }

    static func save(_ setups: [CrowModSetup], bundleID: String) {
        var all: [String: [CrowModSetup]] = [:]
        if let existing = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: [CrowModSetup]].self, from: existing) {
            all = decoded
        }
        all[bundleID] = setups
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func loadDraft(bundleID: String, containerID: String?) -> [String]? {
        guard let containerID else { return nil }
        return UserDefaults.standard.stringArray(forKey: draftKey(bundleID, containerID))
    }

    static func saveDraft(_ mods: [String]?, bundleID: String, containerID: String?) {
        guard let containerID else { return }
        if let mods {
            UserDefaults.standard.set(mods, forKey: draftKey(bundleID, containerID))
        } else {
            UserDefaults.standard.removeObject(forKey: draftKey(bundleID, containerID))
        }
    }
}

/// Per-app mod support. A mod is a file in `<container>/Documents/mods`; disabled mods carry a ".disabled" suffix.
enum CrowMods {
    // assumption: Horizon-iOS keeps mods in Documents/mods of its container; change here if it turns out otherwise.
    static let folderPath = "Documents/mods"
    static let disabledSuffix = ".disabled"
    static let extensions: Set<String> = ["hmod", "hnmod", "zip", "jar"]

    /// Extend this check to support more apps.
    static func supportsMods(_ app: LCAppModel?, name: String) -> Bool {
        if name.lowercased().contains("horizon") || app?.bundleIdentifier.lowercased().contains("horizon") == true { return true }
        guard let c = app?.uiSelectedContainer else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder(in: c.containerURL).path, isDirectory: &isDir) && isDir.boolValue
    }

    static func folder(in container: URL) -> URL { container.appendingPathComponent(folderPath, isDirectory: true) }

    private static func baseName(_ file: String) -> String {
        file.hasSuffix(disabledSuffix) ? String(file.dropLast(disabledSuffix.count)) : file
    }

    static func list(in container: URL) -> [CrowMod] {
        let dir = folder(in: container)
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { url -> CrowMod? in
            let file = url.lastPathComponent
            let base = baseName(file)
            guard extensions.contains((base as NSString).pathExtension.lowercased()) else { return nil }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return CrowMod(name: base, enabled: base == file, size: Int64(size))
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func enabledSet(in container: URL) -> Set<String> {
        Set(list(in: container).filter { $0.enabled }.map { $0.name })
    }

    /// Enables exactly the mods named in `enabledNames` and disables the rest.
    static func setEnabledSet(_ enabledNames: Set<String>, in container: URL) {
        for mod in list(in: container) where mod.enabled != enabledNames.contains(mod.name) {
            try? setEnabled(mod.name, enabledNames.contains(mod.name), in: container)
        }
    }

    /// Throwing variant for the Mods UI so a partially applied setup is reported instead of hidden.
    static func setEnabledSetThrowing(_ enabledNames: Set<String>, in container: URL) throws {
        for mod in list(in: container) where mod.enabled != enabledNames.contains(mod.name) {
            try setEnabled(mod.name, enabledNames.contains(mod.name), in: container)
        }
    }

    static func setEnabled(_ name: String, _ on: Bool, in container: URL) throws {
        let dir = folder(in: container)
        let plain = dir.appendingPathComponent(name)
        let off = dir.appendingPathComponent(name + disabledSuffix)
        let fm = FileManager.default
        let (from, to) = on ? (off, plain) : (plain, off)
        guard fm.fileExists(atPath: from.path) else { return }
        if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
        try fm.moveItem(at: from, to: to)
    }

    static func delete(_ name: String, in container: URL) throws {
        let dir = folder(in: container)
        for file in [name, name + disabledSuffix] {
            let url = dir.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    static func add(_ source: URL, in container: URL) throws {
        let dir = folder(in: container)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let started = source.startAccessingSecurityScopedResource()
        defer { if started { source.stopAccessingSecurityScopedResource() } }
        let name = source.lastPathComponent
        guard (name as NSString).pathExtension.lowercased() == "zip" else {
            // replaces a same-named mod, enabled or disabled
            try? delete(name, in: container)
            try FileManager.default.copyItem(at: source, to: dir.appendingPathComponent(name))
            return
        }
        // A zip is a modpack: pull out its .hmod files so Horizon can load them directly.
        // Only a .zip extension is treated as an archive - a .hmod is itself a zip.
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let installed = try CrowModZip.installMods(from: data, into: dir)
        guard !installed.isEmpty else { throw CrowModZip.ImportError.noMods }
    }
}

@MainActor
final class CrowModsStore: ObservableObject {
    @Published var mods: [CrowMod] = []
    @Published var setups: [CrowModSetup] = []
    @Published var previousSelection: [String]?
    @Published var errorText: String?
    let bundleID: String
    let containerID: String?
    let container: URL?

    init(bundleID: String, containerID: String?, container: URL?) {
        self.bundleID = bundleID
        self.containerID = containerID
        self.container = container
        setups = CrowModSetups.load(bundleID: bundleID)
        previousSelection = CrowModSetups.loadDraft(bundleID: bundleID, containerID: containerID)
        reload()
    }

    func reload() { if let container { mods = CrowMods.list(in: container) } }

    private func run(_ work: (URL) throws -> Void) {
        guard let container else { errorText = "This app has no data container yet. Launch it once first."; return }
        do { try work(container) } catch { errorText = error.localizedDescription }
        reload()
    }

    func toggle(_ mod: CrowMod, _ on: Bool) { run { try CrowMods.setEnabled(mod.name, on, in: $0) } }
    func delete(_ mod: CrowMod) { run { try CrowMods.delete(mod.name, in: $0) } }
    func add(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error): errorText = error.localizedDescription
        case .success(let urls): run { c in for url in urls { try CrowMods.add(url, in: c) } }
        }
    }

    private var enabledNames: Set<String> { Set(mods.filter { $0.enabled }.map(\.name)) }

    func isActive(_ setup: CrowModSetup) -> Bool { enabledNames == Set(setup.mods) }

    /// Saves exactly what is enabled right now; it does not change any mod files.
    func saveSetup(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let setup = CrowModSetup(id: UUID().uuidString, name: trimmed, mods: enabledNames.sorted())
        if let i = setups.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            setups[i] = CrowModSetup(id: setups[i].id, name: trimmed, mods: setup.mods)
        } else {
            setups.append(setup)
        }
        persistSetups()
    }

    func apply(_ setup: CrowModSetup) {
        if container != nil, !isActive(setup), !setups.contains(where: { isActive($0) }) {
            previousSelection = enabledNames.sorted()
            CrowModSetups.saveDraft(previousSelection, bundleID: bundleID, containerID: containerID)
        }
        run { try CrowMods.setEnabledSetThrowing(Set(setup.mods), in: $0) }
    }

    func restorePreviousSelection() {
        guard let previousSelection else { return }
        guard let container else {
            errorText = "This app has no data container yet. Launch it once first."
            return
        }
        do {
            try CrowMods.setEnabledSetThrowing(Set(previousSelection), in: container)
            self.previousSelection = nil
            CrowModSetups.saveDraft(nil, bundleID: bundleID, containerID: containerID)
        } catch {
            errorText = error.localizedDescription
        }
        reload()
    }

    func rename(_ setup: CrowModSetup, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = setups.firstIndex(where: { $0.id == setup.id }) else { return }
        if setups.contains(where: { $0.id != setup.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            errorText = "A setup with that name already exists."
            return
        }
        setups[i].name = trimmed
        persistSetups()
    }

    func delete(_ setup: CrowModSetup) {
        setups.removeAll { $0.id == setup.id }
        persistSetups()
    }

    private func persistSetups() { CrowModSetups.save(setups, bundleID: bundleID) }
}

struct CrowModsView: View {
    let appName: String
    @StateObject private var store: CrowModsStore
    @Environment(\.presentationMode) private var presentationMode
    @State private var importing = false
    @State private var pendingDelete: CrowMod?
    @StateObject private var nameInput = InputHelper()
    @StateObject private var deleteSetupAlert = YesNoHelper()

    init(appName: String, bundleID: String, containerID: String?, container: URL?) {
        self.appName = appName
        _store = StateObject(wrappedValue: CrowModsStore(bundleID: bundleID, containerID: containerID, container: container))
    }

    private var importTypes: [UTType] {
        CrowMods.extensions.compactMap { UTType(filenameExtension: $0) } + [.data]
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                setupBar
                Group {
                    if store.mods.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "puzzlepiece.extension").font(.largeTitle).foregroundColor(.crowDim)
                            Text("No mods yet").font(.crowBody(17, weight: .semibold, relativeTo: .headline)).foregroundColor(.crowTextPrimary)
                            Text("Add .hmod, .hnmod, .zip or .jar files from the Files app.")
                                .font(.crowBody(15, relativeTo: .subheadline)).foregroundColor(.crowDim).multilineTextAlignment(.center)
                        }
                        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            ForEach(store.mods) { mod in
                                Toggle(isOn: Binding(get: { mod.enabled }, set: { store.toggle(mod, $0) })) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(mod.name).font(.crowBody(15, weight: .semibold, relativeTo: .subheadline))
                                            .foregroundColor(.crowTextPrimary).lineLimit(2)
                                        Text(ByteCountFormatter.string(fromByteCount: mod.size, countStyle: .file))
                                            .font(.footnote).foregroundColor(.crowDim)
                                    }
                                }
                                .tint(.crowTeal)
                                .accessibilityLabel("\(mod.name), \(ByteCountFormatter.string(fromByteCount: mod.size, countStyle: .file))")
                                .accessibilityValue(mod.enabled ? "On" : "Off")
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) { pendingDelete = mod } label: { Label("Delete", systemImage: "trash") }
                                }
                                .listRowBackground(Color.crowCard)
                            }
                        }
                    }
                }
            }
            .crowChrome()
            .navigationTitle("\(appName) mods")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") { presentationMode.wrappedValue.dismiss() }.accessibilityLabel("Close mods")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { importing = true } label: { Image(systemName: "plus") }.accessibilityLabel("Add mod from Files")
                }
            }
        }
        .navigationViewStyle(.stack)
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes, allowsMultipleSelection: true) { store.add($0) }
        .textFieldAlert(
            isPresented: $nameInput.show,
            title: "Setup name",
            text: $nameInput.initVal,
            placeholder: "e.g. Survival",
            action: { nameInput.close(result: $0) },
            actionCancel: { _ in nameInput.close(result: nil) }
        )
        .alert("Delete setup?", isPresented: $deleteSetupAlert.show) {
            Button("Delete", role: .destructive) { deleteSetupAlert.close(result: true) }
            Button("Cancel", role: .cancel) { deleteSetupAlert.close(result: false) }
        } message: {
            Text("Mod files stay on disk; only the saved setup is removed.")
        }
        .alert("Delete mod?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete", role: .destructive) { if let m = pendingDelete { store.delete(m) }; pendingDelete = nil }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { Text(pendingDelete?.name ?? "") }
        .alert("Mods", isPresented: Binding(get: { store.errorText != nil }, set: { if !$0 { store.errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.errorText ?? "") }
    }

    private var setupBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            CrowEyebrow("Setups")
            if let previous = store.previousSelection {
                Button { store.restorePreviousSelection() } label: {
                    Label("Restore unsaved selection (\(previous.count) enabled)", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(CrowButton(kind: .ghost, compact: true))
            }
            if store.setups.isEmpty {
                Text("Save the current enabled mods as a named setup.")
                    .font(.crowBody(13, relativeTo: .footnote)).foregroundColor(.crowDim)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.setups) { setup in
                            let on = store.isActive(setup)
                            Button { store.apply(setup) } label: {
                                Text(setup.name)
                                    .font(.crowBody(14, weight: on ? .semibold : .regular, relativeTo: .subheadline))
                                    .foregroundColor(on ? .crowTealText : .crowText)
                                    .lineLimit(1)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 36)
                                    .background(Capsule().fill(on ? Color.crowTeal.opacity(0.18) : Color.crowSurface2))
                                    .overlay(Capsule().strokeBorder(on ? Color.crowTeal.opacity(0.55) : Color.crowLine, lineWidth: 1))
                            }
                            .crowPress()
                            .accessibilityLabel("Apply setup \(setup.name)")
                            .accessibilityAddTraits(on ? .isSelected : [])
                            .contextMenu {
                                Button { Task { await rename(setup) } } label: { Label("Rename", systemImage: "pencil") }
                                Button(role: .destructive) { Task { await confirmDelete(setup) } } label: { Label("Delete", systemImage: "trash") }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.horizontal, -16)
            }
            Button { Task { await saveCurrent() } } label: {
                Label("Save current setup", systemImage: "square.stack.3d.down.right")
            }
            .buttonStyle(CrowButton(kind: .ghost, compact: true))
            .disabled(store.mods.isEmpty)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.crowCard)
        .overlay(Rectangle().frame(height: 1).foregroundColor(Color.crowLine), alignment: .bottom)
    }

    private func askName(_ initial: String) async -> String? {
        let name = ((await nameInput.open(initVal: initial)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func saveCurrent() async {
        guard let name = await askName("") else { return }
        store.saveSetup(named: name)
    }

    private func rename(_ setup: CrowModSetup) async {
        guard let name = await askName(setup.name) else { return }
        store.rename(setup, to: name)
    }

    private func confirmDelete(_ setup: CrowModSetup) async {
        guard await deleteSetupAlert.open() == true else { return }
        store.delete(setup)
    }
}
