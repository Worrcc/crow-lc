import SwiftUI
import GameController
import CrowSyncCore

/// Which half of the Library tab is showing: the console Home, or the full library list.
final class CrowHomeNav: ObservableObject {
    static let shared = CrowHomeNav()
    @Published var showLibrary = false
    /// Search or a game page is over Home.
    @Published var covered = false
}

/// Console-style home, for touch and controller: shelves of covers over the focused game's art,
/// floating glass pills on top, and a game page that grows out of its cover.
struct CrowBigPictureHome: View {
    @ObservedObject private var store = CrowStore.shared
    @ObservedObject private var pad = CrowController.shared
    @ObservedObject private var coord = CrowCoordinator.shared
    @ObservedObject private var nav = CrowHomeNav.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var row = 0
    @State private var cols: [Int: Int] = [:]
    @State private var detail: CrowRowItem?
    @State private var detailAnchor = UnitPoint.center
    @State private var showSettings = false
    @State private var showDownloads = false
    @State private var showSearch = false
    @State private var query = ""
    @State private var searchFilter = 0
    @State private var roms = CrowEmuStorage.library()
    @State private var pickingROM = false
    @State private var playingROM: CrowEmuGame?
    @State private var deletingROM: CrowEmuGame?
    @State private var deleteTask: Task<Void, Never>?
    @GestureState private var sheetDrag: CGFloat = 0

    /// Row -1 is the top bar.
    private static let topRow = -1

    private enum Card: Identifiable {
        case game(CrowRowItem)
        case library, add, updates(Int)
        case console(CrowEmuSystem, String)
        case rom(CrowEmuGame)

        var id: String {
            switch self {
            case .game(let item): return "game." + item.id
            case .library: return "library"
            case .add: return "add"
            case .updates: return "updates"
            case .console(_, let name): return "console." + name
            case .rom(let game): return "rom." + game.id
            }
        }
    }

    private struct Shelf: Identifiable {
        let id: String
        let title: String?
        let cards: [Card]
    }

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

    private var shownROMs: [CrowEmuGame] { roms.filter { $0.id != deletingROM?.id } }

    private var shelves: [Shelf] {
        var first = items.map(Card.game)
        let updates = store.apps.filter { store.status($0) == .update }.count
        if updates > 0 { first.append(.updates(updates)) }
        first += [.library, .add]
        var list = [
            Shelf(id: "games", title: nil, cards: first),
            // only the cores the app links (no N64)
            Shelf(id: "emulators", title: "Crow Emulators", cards: [
                .console(.gba, "GBA / GB"), .console(.snes, "NES / SNES"), .console(.nds, "Nintendo DS"),
            ]),
        ]
        if !shownROMs.isEmpty { list.append(Shelf(id: "roms", title: "Your Games", cards: shownROMs.map(Card.rom))) }
        return list
    }

    private func col(_ r: Int) -> Int {
        let count = r == Self.topRow ? 3 : (shelves.indices.contains(r) ? shelves[r].cards.count : 0)
        return max(0, min(cols[r] ?? 0, count - 1))
    }

    private var focusedCard: Card? {
        let r = max(0, row)
        guard shelves.indices.contains(r), !shelves[r].cards.isEmpty else { return nil }
        return shelves[r].cards[col(r)]
    }

    private var focusedItem: CrowRowItem? {
        if case .game(let item)? = focusedCard { return item }
        return nil
    }

    private func art(_ app: CrowAppEntry) -> (url: URL?, hash: String?) { crowArtwork(app) }

    // MARK: Controller

    /// The Home handles the pad itself; pages opened over it use the focus ring.
    private var owns: Bool {
        sharedModel.selectedTab == .crow && coord.controllerMode && !showSettings && detail == nil && !showDownloads
            && !showSearch && playingROM == nil && !coord.sideMenuOpen && store.message == nil
    }

    private func padAction(_ a: CrowPadAction) -> Bool {
        if a == .back && sharedModel.selectedTab == .crow && !showSettings {
            // sheets and pushed screens above the page go first
            if detail != nil {
                if !CrowFocusEngine.shared.goBack() { closeDetail() }
                return true
            }
            if showSearch { showSearch = false; return true }
        }
        guard owns else { return false }
        switch a {
        case .left, .right:
            move(row, col(row) + (a == .right ? 1 : -1))
        case .down: move(min(row + 1, shelves.count - 1), nil)
        case .up: move(max(row - 1, Self.topRow), nil)
        case .confirm:
            if row == Self.topRow {
                switch col(row) {
                case 0: pickingROM = true
                case 1: showSearch = true
                default: showSettings = true
                }
            } else if let card = focusedCard { activate(card) }
        case .options, .secondary:
            guard let item = focusedItem else { return false }
            openDetail(item)
        case .back: break
        default: return false
        }
        return true
    }

    private func move(_ r: Int, _ c: Int?) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.85)) {
            row = r
            if let c { cols[r] = c; cols[r] = col(r) }
        }
        prefetch()
    }

    /// Pre-render: have the neighbours' art ready before focus reaches them.
    private func prefetch() {
        let r = max(0, row)
        guard shelves.indices.contains(r) else { return }
        let cards = shelves[r].cards
        let c = col(r)
        for i in (c - 1)...(c + 3) where cards.indices.contains(i) {
            if case .game(let item) = cards[i], case .crow(let app) = item, let url = art(app).url {
                Task { await CrowArtCache.load(url) }
            }
        }
    }

    // MARK: Actions

    private func activate(_ card: Card) {
        switch card {
        case .game(let item):
            switch item {
            case .crow(let app):
                if store.status(app) == .installed { CrowSync.shared.play(app) } else { openDetail(item) }
            case .local(let l): store.play(local: l)
            }
        case .library, .updates: nav.showLibrary = true
        case .add: pickingROM = true
        case .console(let system, _):
            // go to the games already added for this console; otherwise add one
            let family: [CrowEmuSystem]
            switch system {
            case .gba, .gb, .gbc: family = [.gba, .gb, .gbc]
            case .nes, .snes: family = [.nes, .snes]
            default: family = [system]
            }
            if let index = shownROMs.firstIndex(where: { family.contains($0.system) }),
               let shelf = shelves.firstIndex(where: { $0.id == "roms" }) {
                move(shelf, index)
            } else {
                pickingROM = true
            }
        case .rom(let game): playingROM = game
        }
    }

    private func openDetail(_ item: CrowRowItem) {
        showSearch = false
        withAnimation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86)) { detail = item }
    }

    private func closeDetail() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.9)) { detail = nil }
    }

    /// The file is removed only once the toast is gone; Undo (or Crow being closed first) keeps it.
    private func delete(_ game: CrowEmuGame) {
        commitDelete()
        withAnimation { deletingROM = game }
        deleteTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled { commitDelete() }
        }
    }

    private func commitDelete() {
        deleteTask?.cancel()
        guard let game = deletingROM else { return }
        CrowEmuStorage.delete(game)
        roms = CrowEmuStorage.library()
        withAnimation { deletingROM = nil }
    }

    private func undoDelete() {
        deleteTask?.cancel()
        withAnimation { deletingROM = nil }
    }

    // MARK: Body

    var body: some View {
        GeometryReader { geo in
            // measures are those of the approved mockup, 874x402 pt
            let u = max(0.8, min(1.5, min(geo.size.width / (geo.size.width > geo.size.height ? 874 : 440), geo.size.height / 402)))
            ZStack {
                backdrop
                content(u, portrait: geo.size.height > geo.size.width)
                    .accessibilityHidden(showSearch || detail != nil)
                if showSearch { search(u).transition(.opacity) }
                if let item = detail { page(item).transition(.scale(scale: 0.3, anchor: detailAnchor).combined(with: .opacity)) }
                if let game = deletingROM {
                    CrowUndoToast(text: "Deleted \(crowCleanROMTitle(game.title))", undo: undoDelete, dismiss: commitDelete)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        // Home draws into the notch margins like a console; the keyboard must not rescale it
        .ignoresSafeArea(.container, edges: .horizontal)
        .ignoresSafeArea(.keyboard)
        .onChange(of: showSearch || detail != nil) { CrowHomeNav.shared.covered = $0 }
        .modifier(CrowEmuLauncher(picking: $pickingROM, game: $playingROM, onImported: { roms = CrowEmuStorage.library() }))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CrowDownloadBar(store: store) { showDownloads = true }
        }
        .sheet(isPresented: $showSettings) {
            CrowSettingsView(store: store).environment(\.colorScheme, .dark)
        }
        .sheet(isPresented: $showDownloads) {
            NavigationView { CrowDownloadsView(store: store) }.navigationViewStyle(.stack).environment(\.colorScheme, .dark)
        }
        .environment(\.colorScheme, .dark)
        .tint(.crowBlue)
        // the tab refreshes the store (a second caller would make save sync run with no apps)
        .onChange(of: store.apps) { _ in prefetch() }
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            roms = CrowEmuStorage.library()
            coord.homeHandler = { padAction($0) }
            CrowFocusEngine.shared.suspended = owns
        }
        .onDisappear { coord.homeHandler = nil; CrowFocusEngine.shared.suspended = false }
        .onChange(of: owns) { CrowFocusEngine.shared.suspended = $0 }
        .alert("Crow", isPresented: Binding(get: { store.message != nil }, set: { if !$0 { store.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.message ?? "") }
    }

    // MARK: Backdrop

    private var backdrop: some View {
        ZStack {
            CrowStarfield()
            if case .crow(let app)? = focusedItem, art(app).url != nil {
                CrowArt(url: art(app).url, hash: art(app).hash).saturation(1.3).id(app.id).transition(.opacity)
            } else if case .local(let l)? = focusedItem, let icon = l.appInfo.iconIsDarkIcon(true) {
                Color.clear.overlay(Image(uiImage: icon).resizable().scaledToFill().blur(radius: 50, opaque: true).opacity(0.6))
                    .clipped()
            }
            LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.1), .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    // MARK: Layout

    private func content(_ u: CGFloat, portrait: Bool) -> some View {
        VStack(spacing: 0) {
            topBar(u, portrait: portrait)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 10 * u) {
                        if items.isEmpty && store.source == "nothing" && store.lastError == nil {
                            HStack(spacing: 12 * u) {
                                ForEach(0..<6, id: \.self) { _ in
                                    CrowSkeleton().frame(width: 103 * u, height: 138 * u).clipShape(crowSquircle(13 * u))
                                }
                            }
                            .padding(.horizontal, 56 * u)
                        } else {
                            ForEach(Array(shelves.enumerated()), id: \.element.id) { r, shelf in
                                shelfView(shelf, r, u).id(r)
                            }
                        }
                        if let error = store.lastError, items.isEmpty {
                            VStack(spacing: 10) {
                                Text("Couldn't load your library").font(.headline).foregroundColor(.white)
                                Text(error).font(.subheadline).foregroundColor(.white.opacity(0.7)).multilineTextAlignment(.center)
                                Button("Try again") { Task { await store.refresh() } }
                                    .buttonStyle(CrowButton(kind: .install, compact: true))
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.top, 8 * u)
                    .padding(.bottom, 90)
                }
                .onChange(of: row) { r in withAnimation { proxy.scrollTo(max(0, r), anchor: r <= 0 ? .top : .center) } }
            }
        }
    }

    private func shelfView(_ shelf: Shelf, _ r: Int, _ u: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6 * u) {
            if let title = shelf.title {
                Text(title).font(.system(size: 22 * u, weight: .bold)).foregroundColor(.white)
                    .padding(.horizontal, 56 * u)
                    .accessibilityAddTraits(.isHeader)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .bottom, spacing: 12 * u) {
                        ForEach(Array(shelf.cards.enumerated()), id: \.element.id) { c, card in
                            cardView(card, r, c, u).id(c)
                        }
                    }
                    .padding(.horizontal, 56 * u)
                    .padding(.vertical, 6)
                }
                .onChange(of: cols[r]) { c in
                    if let c { withAnimation { proxy.scrollTo(c, anchor: UnitPoint(x: 0.12, y: 0.5)) } }
                }
            }
        }
    }

    private func cardSize(_ card: Card, big: Bool, u: CGFloat) -> CGSize {
        if case .console = card { return CGSize(width: (big ? 174 : 158) * u, height: (big ? 232 : 211) * u) }
        return CGSize(width: (big ? 154 : 103) * u, height: (big ? 207 : 138) * u)
    }

    private func cardView(_ card: Card, _ r: Int, _ c: Int, _ u: CGFloat) -> some View {
        let selected = max(0, row) == r && col(r) == c
        let big = selected && row >= 0
        let size = cardSize(card, big: big, u: u)
        return GeometryReader { geo in
            Button {
                // first tap focuses, second opens
                if big {
                    remember(geo.frame(in: .global))
                    activate(card)
                } else {
                    move(r, c)
                }
            } label: {
                face(card, big: big, u: u)
                    .frame(width: size.width, height: size.height)
                    .clipShape(crowSquircle(14 * u))
                    .overlay(crowSquircle(14 * u).strokeBorder(Color.white.opacity(big ? 0.9 : 0.12), lineWidth: big && owns ? 3 : 1))
                    .contentShape(crowSquircle(14 * u))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label(card))
            .contextMenu {
                if case .game(let item) = card {
                    Button { openDetail(item) } label: { Label("Details", systemImage: "info.circle") }
                }
                if case .rom(let game) = card {
                    Button(role: .destructive) { delete(game) } label: { Label("Delete", systemImage: "trash") }
                }
            }
            .overlay(alignment: .topTrailing) {
                if big, case .game(let item) = card {
                    Button {
                        remember(geo.frame(in: .global))
                        openDetail(item)
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 13 * u, weight: .bold)).foregroundColor(.white)
                            .frame(width: 30 * u, height: 30 * u).crowGlass(Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Details for \(item.name)")
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func remember(_ frame: CGRect) {
        let screen = UIScreen.main.bounds
        detailAnchor = UnitPoint(x: frame.midX / screen.width, y: frame.midY / screen.height)
    }

    private func label(_ card: Card) -> String {
        switch card {
        case .game(let item): return item.name
        case .library: return "View all games"
        case .add: return "Add a game"
        case .updates(let n): return "\(n) updates"
        case .console(_, let name): return name
        case .rom(let game): return crowCleanROMTitle(game.title)
        }
    }

    @ViewBuilder
    private func face(_ card: Card, big: Bool, u: CGFloat) -> some View {
        switch card {
        case .game(let item): gameFace(item, big: big, u: u)
        case .library: shortcut("square.grid.3x2.fill", "View all games", big: big, u: u)
        case .add: shortcut("plus", "Add a game", big: big, u: u)
        case .updates(let n): shortcut("arrow.triangle.2.circlepath", "\(n) update\(n == 1 ? "" : "s")", big: big, u: u)
        case .console(let system, let name):
            ZStack(alignment: .bottomLeading) {
                Color.black
                CrowConsoleArt(system: system).padding(.bottom, 34 * u)
                Text(name).font(.system(size: 15 * u, weight: .bold)).foregroundColor(.white).padding(14 * u)
            }
        case .rom(let game):
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [game.system.tileColor, .black], startPoint: .top, endPoint: .bottom)
                Text(game.system.rawValue.uppercased()).font(.system(size: 22 * u, weight: .black)).foregroundColor(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(alignment: .leading, spacing: 6 * u) {
                    Text(crowCleanROMTitle(game.title)).font(.system(size: (big ? 14 : 12) * u, weight: .bold)).foregroundColor(.white).lineLimit(2)
                    if big { pill("Play", u) }
                }
                .padding(10 * u)
            }
        }
    }

    private func gameFace(_ item: CrowRowItem, big: Bool, u: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            gameArt(item, u: u)
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 6 * u) {
                Text(item.name).font(.system(size: (big ? 15 : 12) * u, weight: .bold)).foregroundColor(.white).lineLimit(2)
                if big { pill(actionTitle(item), u) }
            }
            .padding(10 * u)
            badge(item, u).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(8 * u)
        }
    }

    @ViewBuilder
    private func gameArt(_ item: CrowRowItem, u: CGFloat) -> some View {
        switch item {
        case .crow(let app):
            if let url = art(app).url {
                CrowArt(url: url, hash: art(app).hash)
            } else {
                ZStack {
                    CrowArt(url: nil)
                    CrowIconView(url: app.icon, name: app.name, size: 70 * u)
                }
            }
        case .local(let l):
            ZStack {
                CrowArt(url: nil)
                Image(uiImage: l.appInfo.iconIsDarkIcon(true) ?? UIImage()).resizable().scaledToFit()
                    .frame(width: 70 * u, height: 70 * u).clipShape(crowSquircle(16 * u))
            }
        }
    }

    private func pill(_ title: String, _ u: CGFloat) -> some View {
        HStack(spacing: 6 * u) {
            Image(systemName: pad.isConnected ? "xmark.circle" : "play.fill").font(.system(size: 13 * u, weight: .semibold))
            Text(title).font(.system(size: 13 * u, weight: .semibold))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 11 * u)
        .frame(height: 30 * u)
        .background(Capsule().fill(Color.black.opacity(0.6)))
    }

    private func shortcut(_ symbol: String, _ title: String, big: Bool, u: CGFloat) -> some View {
        VStack(spacing: 10 * u) {
            Image(systemName: symbol).font(.system(size: 28 * u, weight: .semibold))
            Text(title).font(.system(size: 13 * u, weight: .semibold)).multilineTextAlignment(.center)
        }
        .foregroundColor(big ? .black : .white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(big ? Color(white: 0.95) : Color(white: 0.55).opacity(0.5))
    }

    @ViewBuilder
    private func badge(_ item: CrowRowItem, _ u: CGFloat) -> some View {
        if case .crow(let app) = item {
            if store.active?.id == app.id {
                tag("Downloading", u)
            } else if store.status(app) == .update {
                tag("Update", u)
            } else if store.status(app) == .notInstalled {
                tag("Get", u)
            }
        }
    }

    private func tag(_ text: String, _ u: CGFloat) -> some View {
        Text(text).font(.system(size: 11 * u, weight: .bold)).foregroundColor(.black)
            .padding(.horizontal, 8 * u).padding(.vertical, 3 * u)
            .background(Capsule().fill(Color(crowHex: 0xF8E44A)))
    }

    /// Optimistic: the label changes on the tap, before the download or launch reports anything.
    private func actionTitle(_ item: CrowRowItem) -> String {
        if case .crow(let app) = item {
            if store.launching?.id == app.id { return "Starting…" }
            if store.active?.id == app.id { return "Downloading…" }
            switch store.status(app) {
            case .installed: return "Play"
            case .update: return "Update"
            case .notInstalled: return "Get"
            }
        }
        return "Play"
    }

    // MARK: Top bar

    private func topBar(_ u: CGFloat, portrait: Bool) -> some View {
        let d = max(44, 41 * u)
        return HStack(spacing: 8 * u) {
            CrowMarkView(size: 24 * u).foregroundColor(.white)
                .frame(width: d, height: d).crowGlass(Circle())
                .accessibilityHidden(true)
            round("plus", d, u, focus: 0, label: "Add a game") { pickingROM = true }
            Button { showSearch = true } label: {
                HStack(spacing: 8 * u) {
                    Image(systemName: "magnifyingglass")
                    Text("Find a game").lineLimit(1)
                }
                .font(.system(size: 14 * u, weight: .semibold)).foregroundColor(.white)
                .padding(.horizontal, 18 * u).frame(height: d)
                .crowGlass(Capsule())
                .overlay(ring(Capsule(), 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            round("gearshape.fill", d, u, focus: 2, label: "Crow Settings") { showSettings = true }
            if !portrait { status(d, u) }
        }
        .padding(.horizontal, 19 * u)
        .padding(.top, 8 * u)
    }

    private func ring<S: InsettableShape>(_ shape: S, _ c: Int) -> some View {
        shape.strokeBorder(Color.white, lineWidth: 3).opacity(owns && row == Self.topRow && col(Self.topRow) == c ? 1 : 0)
    }

    private func round(_ symbol: String, _ d: CGFloat, _ u: CGFloat, focus: Int, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17 * u, weight: .semibold)).foregroundColor(.white)
                .frame(width: d, height: d).crowGlass(Circle())
                .overlay(ring(Circle(), focus))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func status(_ d: CGFloat, _ u: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 15)) { time in
            HStack(spacing: 10 * u) {
                Text(time.date, style: .time)
                if pad.isConnected { Image(systemName: "gamecontroller") }
                battery
            }
            .font(.system(size: 14 * u, weight: .semibold)).foregroundColor(.white)
            .padding(.horizontal, 16 * u).frame(height: d)
            .crowGlass(Capsule())
        }
    }

    @ViewBuilder
    private var battery: some View {
        let level = UIDevice.current.batteryLevel
        if level >= 0 {
            Image(systemName: level > 0.75 ? "battery.100" : level > 0.4 ? "battery.50" : "battery.25")
                .accessibilityLabel("Battery \(Int(level * 100)) percent")
        }
    }

    // MARK: Search

    private var results: [CrowRowItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            (q.isEmpty || item.name.localizedCaseInsensitiveContains(q))
                && (searchFilter == 0 || (searchFilter == 1) == isInstalled(item))
        }
    }

    private var romResults: [CrowEmuGame] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if searchFilter == 2 { return [] }
        return shownROMs.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }
    }

    private func closeSearch() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showSearch = false; query = "" }
    }

    private func search(_ u: CGFloat) -> some View {
        VStack(spacing: 10 * u) {
            HStack(spacing: 10) {
                Button(action: closeSearch) {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundColor(.white)
                        .frame(width: 44, height: 44).crowGlass(Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("Close search")
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(.white.opacity(0.7))
                    TextField("Search games", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.search)
                }
                .padding(.horizontal, 16).frame(height: 44).crowGlass(Capsule())
                .frame(maxWidth: 420)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(dismissDrag(closeSearch))
            filterChips
            ScrollView {
                searchGrid(u)
                if results.isEmpty && romResults.isEmpty { Text("No matches").foregroundColor(.crowDim).padding(30) }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .background(Color.crowBG.opacity(0.96).ignoresSafeArea())
        .offset(y: sheetDrag)
    }

    private var filterChips: some View {
        HStack(spacing: 8) {
            ForEach(Array(["All", "Installed", "Available"].enumerated()), id: \.offset) { i, title in
                Button { searchFilter = i } label: {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(searchFilter == i ? .black : .white)
                        .padding(.horizontal, 14).frame(height: 34)
                        .background(Capsule().fill(searchFilter == i ? Color.white : Color.white.opacity(0.14)))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func searchGrid(_ u: CGFloat) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170 * u), spacing: 12)], spacing: 12) {
            ForEach(results) { item in
                result(item.name, u, art: gameArt(item, u: u * 0.7)) { openDetail(item) }
            }
            ForEach(romResults) { game in
                result(crowCleanROMTitle(game.title), u, art: LinearGradient(colors: [game.system.tileColor, .black], startPoint: .top, endPoint: .bottom)) {
                    showSearch = false
                    playingROM = game
                }
            }
        }
    }

    private func result<Art: View>(_ name: String, _ u: CGFloat, art: Art, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            art
                .frame(height: 96 * u)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .bottomLeading) {
                    Text(name).font(.system(size: 13 * u, weight: .bold)).foregroundColor(.white).shadow(radius: 4).padding(10).lineLimit(1)
                }
                .clipShape(crowSquircle(14 * u))
                .contentShape(crowSquircle(14 * u))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }

    // MARK: Game page

    private func page(_ item: CrowRowItem) -> some View {
        VStack(spacing: 0) {
            pageHandle
            NavigationView { CrowAppPage(item: item, store: store, onClose: closeDetail) }
                .navigationViewStyle(.stack)
        }
        .background(Color.crowBG.ignoresSafeArea())
        .offset(y: sheetDrag)
    }

    /// Drag here to dismiss; the page below keeps its own scrolling.
    private var pageHandle: some View {
        ZStack {
            Capsule().fill(Color.white.opacity(0.35)).frame(width: 40, height: 5)
            HStack {
                Spacer()
                Button(action: closeDetail) {
                    Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                        .frame(width: 34, height: 34).crowGlass(Circle()).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).accessibilityLabel("Close")
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(dismissDrag(closeDetail))
    }

    private func dismissDrag(_ close: @escaping () -> Void) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($sheetDrag) { g, state, _ in state = max(0, g.translation.height) }
            .onEnded { g in if g.predictedEndTranslation.height > 120 { close() } }
    }
}
