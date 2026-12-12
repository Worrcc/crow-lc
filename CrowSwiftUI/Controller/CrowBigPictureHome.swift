import SwiftUI
import GameController

/// Console-style home (shown while a pad is connected): a shelf of game icons on top, the focused game's
/// headliner art behind it, and its playtime / version / size below, plus controller battery in the corner.
struct CrowBigPictureHome: View {
    @ObservedObject private var store = CrowStore.shared
    @ObservedObject private var sync = CrowSync.shared
    @ObservedObject private var pad = CrowController.shared
    @State private var selectedID: String?
    @State private var detail: CrowRowItem?
    @State private var showSettings = false
    @State private var showDownloads = false
    @State private var battery: (level: Float, charging: Bool)?

    private let tick = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    // MARK: Data

    private func lc(_ item: CrowRowItem) -> LCAppModel? {
        switch item {
        case .crow(let app): return store.lcApp(app)
        case .local(let l): return l
        }
    }

    private func isInstalled(_ item: CrowRowItem) -> Bool {
        if case .crow(let app) = item { return store.status(app) != .notInstalled }
        return true
    }

    private func seconds(_ item: CrowRowItem) -> Double { lc(item)?.appInfo.crowPlaySeconds ?? 0 }

    /// Installed games first, most played first; then what is available to install.
    private var items: [CrowRowItem] {
        let all = store.apps.map(CrowRowItem.crow) + store.localApps.map(CrowRowItem.local)
        let mine = all.filter(isInstalled).sorted { seconds($0) > seconds($1) }
        return mine + all.filter { !isInstalled($0) }
    }

    private enum PadFocus { case shelf, play, more, gear }
    @State private var pf: PadFocus = .shelf
    @ObservedObject private var coord = CrowCoordinator.shared
    @EnvironmentObject private var sharedModel: SharedModel

    /// The Home handles the pad itself (the accessibility-tree focus ring was unreliable on SwiftUI here).
    private var owns: Bool {
        sharedModel.selectedTab == .crow && coord.controllerMode && !showSettings && detail == nil && !showDownloads && !coord.sideMenuOpen && store.message == nil
    }

    private func padAction(_ a: CrowPadAction) -> Bool {
        guard owns else { return false }
        let list = items
        switch a {
        case .left, .right:
            let d = a == .right ? 1 : -1
            switch pf {
            case .shelf:
                if let i = list.firstIndex(where: { $0.id == selected?.id }), list.indices.contains(i + d) {
                    withAnimation(.easeInOut(duration: 0.25)) { selectedID = list[i + d].id }
                }
            case .play: if d > 0 { pf = .more }
            case .more: if d < 0 { pf = .play }
            case .gear: break
            }
        case .down: pf = pf == .gear ? .shelf : (pf == .shelf ? .play : pf)
        case .up: pf = (pf == .play || pf == .more) ? .shelf : (pf == .shelf ? .gear : pf)
        case .confirm:
            switch pf {
            case .shelf, .play: if let s = selected { open(s) }
            case .more: detail = selected
            case .gear: showSettings = true
            }
        case .back: break // nothing to close on the Home root
        default: return false
        }
        return true
    }

    private func ringed<S: Shape>(_ shape: S, _ f: PadFocus) -> some View {
        shape.stroke(Color.white, lineWidth: 3).padding(-5).opacity(owns && pf == f ? 1 : 0)
    }

    private var selected: CrowRowItem? {
        let list = items
        return list.first { $0.id == selectedID } ?? list.first
    }

    // MARK: Body

    var body: some View {
        NavigationView {
            GeometryReader { geo in
                // scrolls so the info panel stays reachable when the screen is short (landscape)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        topBar
                        if items.isEmpty {
                            Spacer(); emptyState; Spacer()
                        } else {
                            shelf
                            Spacer(minLength: 16)
                            if let item = selected { panel(item) }
                        }
                    }
                    .frame(width: geo.size.width)
                    .frame(minHeight: geo.size.height, alignment: .top)
                }
            }
            .background(backdrop)
            .background(
                NavigationLink(destination: CrowDownloadsView(store: store), isActive: $showDownloads) { EmptyView() }.hidden()
            )
            .background(
                NavigationLink(isActive: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })) {
                    if let d = detail { CrowAppPage(item: d, store: store) }
                } label: { EmptyView() }.hidden()
            )
            .navigationBarHidden(true)
        }
        .navigationViewStyle(.stack)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CrowDownloadBar(store: store) { showDownloads = true }
        }
        .sheet(isPresented: $showSettings) {
            CrowSettingsView(store: store).environment(\.colorScheme, .dark)
        }
        .environment(\.colorScheme, .dark)
        .tint(.crowBlue)
        .task { await store.refresh() }
        .onAppear {
            readBattery()
            coord.homeHandler = { padAction($0) }
            CrowFocusEngine.shared.suspended = owns
        }
        .onDisappear { coord.homeHandler = nil; CrowFocusEngine.shared.suspended = false }
        .onChange(of: owns) { CrowFocusEngine.shared.suspended = $0 }
        .onReceive(tick) { _ in readBattery() }
        .onChange(of: pad.isConnected) { _ in readBattery() }
        // the focus ring "hovering" a tile selects it (its accessibility label is the game's name)
        .onReceive(NotificationCenter.default.publisher(for: .crowFocusChanged)) { note in
            guard let label = note.userInfo?["label"] as? String,
                  let hit = items.first(where: { $0.name == label }), hit.id != selectedID else { return }
            withAnimation(.easeInOut(duration: 0.25)) { selectedID = hit.id }
        }
        .alert("Crow", isPresented: Binding(get: { store.message != nil }, set: { if !$0 { store.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.message ?? "") }
    }

    // MARK: Backdrop

    private var backdrop: some View {
        ZStack {
            Color.crowBG
            if let item = selected { Color.clear.overlay(hero(item)).clipped().id(item.id).transition(.opacity) }
            LinearGradient(colors: [.black.opacity(0.55), .clear, .black.opacity(0.88)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func hero(_ item: CrowRowItem) -> some View {
        switch item {
        case .crow(let app):
            if let url = app.hero {
                AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: { CrowHeroBackdrop(app: app) }
            } else {
                CrowHeroBackdrop(app: app)
            }
        case .local(let l):
            if let icon = l.appInfo.iconIsDarkIcon(true) {
                Image(uiImage: icon).resizable().scaledToFill().blur(radius: 40, opaque: true).saturation(1.6).opacity(0.5)
            }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 14) {
            Text("Games").font(.system(size: 22, weight: .bold)).foregroundColor(.white)
            Spacer()
            batteryRing
            Text(Date(), style: .time).font(.system(size: 17, weight: .medium)).foregroundColor(.white)
                .accessibilityHidden(true)
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").font(.system(size: 18)).foregroundColor(.white)
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .overlay(ringed(Circle(), .gear))
            .accessibilityLabel("Crow Settings")
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private var batteryRing: some View {
        let level = CGFloat(battery?.level ?? 0)
        let tint: Color = (battery?.charging == true) ? .crowGreen : (level < 0.25 ? .crowWarning : .crowGreen)
        return ZStack {
            Circle().stroke(Color.white.opacity(0.18), lineWidth: 3)
            Circle().trim(from: 0, to: battery == nil ? 0 : level)
                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
            Image(systemName: "gamecontroller.fill").font(.system(size: 13)).foregroundColor(.white)
        }
        .overlay(alignment: .bottomTrailing) {
            // charging: a battery with a bolt sits on top of the controller icon
            if battery?.charging == true {
                ZStack {
                    Image(systemName: "battery.100").font(.system(size: 17)).foregroundColor(.crowGreen)
                    Image(systemName: "bolt.fill").font(.system(size: 8, weight: .black)).foregroundColor(.black)
                }
                .padding(2).background(Circle().fill(Color.crowBG)).offset(x: 8, y: 8)
            }
        }
        .frame(width: 34, height: 34)
        .opacity(battery == nil ? 0.35 : 1)
        .accessibilityHidden(true)
    }

    private func readBattery() {
        guard let b = (GCController.controllers().compactMap { $0.battery }.first(where: { $0.batteryState != .unknown }) ?? GCController.controllers().first?.battery) else { battery = nil; return }
        battery = (b.batteryLevel, b.batteryState == .charging || b.batteryState == .full)
    }

    // MARK: Shelf

    private var shelf: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(items) { item in tile(item).id(item.id) }
                }
                .padding(.horizontal, 24)
                .padding(.top, 26)
                .padding(.bottom, 8)
            }
            .onChange(of: selectedID) { id in if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } } }
        }
    }

    private func tile(_ item: CrowRowItem) -> some View {
        let isSel = item.id == selected?.id
        // pad focus on Play / details / gear: only that control is highlighted, the tile just stays selected
        let focused = isSel && (!owns || pf == .shelf)
        return Button {
            // touch: first tap selects, second opens; the pad has already selected it by focusing it
            if isSel { open(item) } else { withAnimation(.easeInOut(duration: 0.25)) { selectedID = item.id } }
        } label: {
            VStack(spacing: 8) {
                icon(item, size: 76)
                    .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .stroke(Color.white.opacity(focused ? 0.9 : 0), lineWidth: 2.5))
                    .overlay(alignment: .topTrailing) { badge(item) }
                    .scaleEffect(focused ? 1.18 : 1)
                    .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: 14, y: 6)
                Text(item.name).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    .lineLimit(1).frame(width: 96).opacity(focused ? 1 : 0)
                    .padding(.top, focused ? 8 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .animation(.easeInOut(duration: 0.2), value: focused)
    }

    @ViewBuilder
    private func badge(_ item: CrowRowItem) -> some View {
        if case .crow(let app) = item {
            if store.active?.id == app.id {
                ProgressView().scaleEffect(0.7).frame(width: 22, height: 22).background(Circle().fill(Color.crowBG)).offset(x: 6, y: -6)
            } else if store.status(app) == .update {
                Circle().fill(Color.crowTeal).frame(width: 14, height: 14).overlay(Circle().stroke(Color.crowBG, lineWidth: 2)).offset(x: 5, y: -5)
            } else if store.status(app) == .notInstalled {
                Image(systemName: "arrow.down.circle.fill").font(.system(size: 20)).foregroundColor(.white)
                    .background(Circle().fill(Color.crowBG)).offset(x: 6, y: -6)
            }
        }
    }

    @ViewBuilder
    private func icon(_ item: CrowRowItem, size: CGFloat) -> some View {
        switch item {
        case .crow(let app):
            CrowIconView(url: app.icon, name: app.name, size: size)
                .opacity(store.status(app) == .notInstalled ? 0.6 : 1)
        case .local(let l):
            Image(uiImage: l.appInfo.iconIsDarkIcon(true) ?? UIImage())
                .resizable().scaledToFill().frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        }
    }

    // MARK: Selected game

    private func panel(_ item: CrowRowItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.name).font(.system(size: 34, weight: .bold)).foregroundColor(.white).lineLimit(2)
            if case .crow(let app) = item, !app.summary.isEmpty {
                Text(app.summary).font(.system(size: 15)).foregroundColor(.white.opacity(0.75)).lineLimit(2)
            }
            HStack(spacing: 12) {
                Button { open(item) } label: {
                    Label(actionTitle(item), systemImage: actionIcon(item))
                        .font(.system(size: 17, weight: .semibold)).foregroundColor(.black)
                        .padding(.horizontal, 26).frame(height: 48)
                        .background(Capsule().fill(Color.white))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .overlay(ringed(Capsule(), .play))
                .accessibilityLabel("\(actionTitle(item)) \(item.name)")
                Button { detail = item } label: {
                    Image(systemName: "ellipsis").font(.system(size: 18, weight: .bold)).foregroundColor(.white)
                        .frame(width: 48, height: 48).background(Circle().fill(Color.white.opacity(0.18)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .overlay(ringed(Circle(), .more))
                .accessibilityLabel("Details for \(item.name)")
            }
            stats(item)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stats(_ item: CrowRowItem) -> some View {
        var cards: [(String, String, String)] = []
        cards.append(("clock.fill", "Playtime", hours(seconds(item))))
        switch item {
        case .crow(let app):
            let v: String? = lc(item)?.appInfo.version()
            cards.append(("tag.fill", "Version", (v?.isEmpty == false ? v! : app.version)))
            if let size = app.size { cards.append(("internaldrive.fill", "Size", crowBytes(size))) }
            if store.status(app) == .update { cards.append(("arrow.triangle.2.circlepath", "Status", "Update available")) }
        case .local:
            if let v: String = lc(item)?.appInfo.version(), !v.isEmpty { cards.append(("tag.fill", "Version", v)) }
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(cards.indices, id: \.self) { i in
                    HStack(spacing: 10) {
                        Image(systemName: cards[i].0).font(.system(size: 15)).foregroundColor(.white.opacity(0.8))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(cards[i].1).font(.system(size: 11, weight: .medium)).foregroundColor(.white.opacity(0.6))
                            Text(cards[i].2).font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.4)))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1))
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func hours(_ s: Double) -> String {
        if s < 60 { return "Not played" }
        let m = Int(s / 60)
        return m < 60 ? "\(m) min" : String(format: "%.1f hrs", s / 3600)
    }

    // MARK: Actions

    private func actionTitle(_ item: CrowRowItem) -> String {
        if case .crow(let app) = item {
            switch store.status(app) {
            case .installed: return "Play"
            case .update: return "Update"
            case .notInstalled: return "Install"
            }
        }
        return "Play"
    }

    private func actionIcon(_ item: CrowRowItem) -> String {
        actionTitle(item) == "Play" ? "play.fill" : "arrow.down.circle.fill"
    }

    private func open(_ item: CrowRowItem) {
        switch item {
        case .crow(let app):
            if store.status(app) == .installed { sync.play(app) } else { detail = item }
        case .local(let l):
            store.play(local: l)
        }
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 12) {
            if store.lastError == nil && store.source == "nothing" {
                ProgressView().tint(.crowBlue)
                Text("Loading your library…").font(.subheadline).foregroundColor(.white.opacity(0.7))
            } else {
                let failed = store.lastError != nil
                Image(systemName: failed ? "exclamationmark.icloud" : "square.stack.3d.up.slash")
                    .font(.system(size: 40)).foregroundColor(.white.opacity(0.7)).accessibilityHidden(true)
                Text(failed ? "Couldn't load your library" : "No games yet").font(.headline).foregroundColor(.white)
                Text(store.lastError ?? "The manifest has no apps. Check the manifest URL in Settings.")
                    .font(.subheadline).foregroundColor(.white.opacity(0.7)).multilineTextAlignment(.center)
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
    }
}
