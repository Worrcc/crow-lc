import SwiftUI

struct CrowBigPictureHome: View {
    @ObservedObject private var store = CrowStore.shared
    @State private var showSettings = false
    @State private var showDownloads = false

    private var updates: [CrowAppEntry] { store.apps.filter { store.status($0) == .update } }
    private var installed: [CrowAppEntry] { store.apps.filter { store.status($0) == .installed } }
    private var available: [CrowAppEntry] { store.apps.filter { store.status($0) == .notInstalled } }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    if store.apps.isEmpty {
                        emptyState
                    } else {
                        heroShelf
                        shelf("Updates", apps: updates)
                        shelf("Installed", apps: installed)
                        shelf("Available", apps: available)
                    }
                }
                .padding(.vertical, 16)
            }
            .background(CrowBackground())
            .refreshable { await store.refresh() }
            .background(
                NavigationLink(destination: CrowDownloadsView(store: store), isActive: $showDownloads) { EmptyView() }
                    .hidden()
            )
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CrowDownloadBar(store: store) { showDownloads = true }
        }
        .sheet(isPresented: $showSettings) {
            CrowSettingsView(store: store)
                .environment(\.colorScheme, .dark)
        }
        .environment(\.colorScheme, .dark)
        .tint(.crowBlue)
        .task { await store.refresh() }
        .alert("Crow", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
    }

    private var header: some View {
        HStack {
            Text("Home").font(.largeTitle.bold()).foregroundColor(.white)
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(.crowText)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: crowRadius, style: .continuous).fill(Color.crowCard))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Crow Settings")
        }
        .padding(.horizontal, 16)
    }

    private var heroShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(store.apps.indices, id: \.self) { index in
                        let app = store.apps[index]
                        NavigationLink(destination: CrowAppPage(app: app, store: store)) {
                            heroTile(app, width: index == 0 ? 336 : 260)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(app.name), \(statusLabel(app))")
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func heroTile(_ app: CrowAppEntry, width: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let hero = app.hero {
                    AsyncImage(url: hero) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        CrowHeroBackdrop(app: app)
                    }
                } else {
                    CrowHeroBackdrop(app: app)
                }
            }
            LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 6) {
                Text(app.name).font(.headline).foregroundColor(.white).lineLimit(1)
                if let pill = statusPill(app) { pill }
            }
            .padding(16)
        }
        .frame(width: width, height: width * 9 / 16)
        .clipShape(RoundedRectangle(cornerRadius: crowCardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: crowCardRadius, style: .continuous).strokeBorder(Color.crowCardEdge, lineWidth: 1))
    }

    @ViewBuilder
    private func shelf(_ title: String, apps: [CrowAppEntry]) -> some View {
        if !apps.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                CrowSectionHeader(title: title, count: apps.count)
                    .padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(apps) { app in
                            NavigationLink(destination: CrowAppPage(app: app, store: store)) {
                                VStack(alignment: .leading, spacing: 8) {
                                    CrowIconView(url: app.icon, name: app.name, size: 72)
                                    Text(app.name).font(.headline).foregroundColor(.white).lineLimit(1)
                                    if let pill = statusPill(app) { pill }
                                }
                                .frame(width: 148, alignment: .leading)
                                .padding(12)
                                .frame(minHeight: 148, alignment: .topLeading)
                                .background(RoundedRectangle(cornerRadius: crowCardRadius, style: .continuous).fill(Color.crowCard))
                                .overlay(RoundedRectangle(cornerRadius: crowCardRadius, style: .continuous).strokeBorder(Color.crowCardEdge, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("\(app.name), \(statusLabel(app))")
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if store.lastError == nil && store.source == "nothing" {
                ProgressView().tint(.crowBlue)
                Text("Loading your library…").font(.subheadline).foregroundColor(.crowDim)
            } else {
                let failed = store.lastError != nil
                Image(systemName: failed ? "exclamationmark.icloud" : "square.stack.3d.up.slash")
                    .font(.system(size: 40)).foregroundColor(.crowDim).accessibilityHidden(true)
                Text(failed ? "Couldn't load your library" : "No apps yet").font(.headline).foregroundColor(.white)
                Text(store.lastError ?? "The manifest has no apps. Check the manifest URL in Settings.")
                    .font(.subheadline).foregroundColor(.crowDim).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    if failed {
                        Button("Try again") { Task { await store.refresh() } }
                            .buttonStyle(CrowButton(kind: .install, compact: true))
                    }
                    Button("Settings") { showSettings = true }
                        .buttonStyle(CrowButton(kind: .plain, compact: true))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .crowCard()
        .padding(.horizontal, 16)
    }

    private func statusLabel(_ app: CrowAppEntry) -> String {
        if store.active?.id == app.id {
            return store.status(app) == .notInstalled ? "Installing" : "Updating"
        }
        switch store.status(app) {
        case .update: return "Update available"
        case .installed: return "Installed"
        case .notInstalled: return "Available to install"
        }
    }

    private func statusPill(_ app: CrowAppEntry) -> CrowPill? {
        if store.active?.id == app.id {
            let verb = store.status(app) == .notInstalled ? "Installing" : "Updating"
            return CrowPill(text: store.installing ? "\(verb)…" : "\(verb) \(Int(store.fraction * 100))%", color: .crowBlue)
        }
        return store.status(app) == .update ? CrowPill(text: "Update", color: .crowBlue) : nil
    }
}
