import SwiftUI
import Combine
import UIKit

/// Glue: pad actions -> focus engine / side menu / tab switching; Big Picture chrome (tab bar hidden, hint bar space).
@MainActor
final class CrowCoordinator: ObservableObject {
    static let shared = CrowCoordinator()

    @Published var sideMenuOpen = false
    /// True while a pad is the active input: LCTabView hides CrowTabBar and reserves the hint bar's space.
    @Published var controllerMode = false
    private static let sideMenuWidth: CGFloat = 340

    /// Set by the console Home: returns true when it consumed the action.
    var homeHandler: ((CrowPadAction) -> Bool)?

    private weak var sharedModel: SharedModel?
    private var bag = Set<AnyCancellable>()
    private var started = false

    func start(sharedModel: SharedModel) {
        self.sharedModel = sharedModel
        guard !started else { return }
        started = true
        let pad = CrowController.shared
        let engine = CrowFocusEngine.shared
        pad.start()
        engine.contextProvider = { [weak self] in "\(String(describing: self?.sharedModel?.selectedTab))" }
        pad.onAction = { [weak self] in self?.handle($0) }
        pad.onScroll = { engine.scroll($0) }

        // ring shows only in controller mode with a pad attached; touching the screen hides it again
        Publishers.CombineLatest(pad.$inputMode, pad.$isConnected)
            .sink { [weak self] mode, connected in
                let on = connected && mode == .controller
                engine.setActive(on)
                if !on { self?.sideMenuOpen = false }
                self?.controllerMode = on
            }
            .store(in: &bag)

        $sideMenuOpen
            .removeDuplicates()
            .sink { open in
                engine.frameFilter = open ? CGRect(x: 0, y: -10_000, width: Self.sideMenuWidth, height: 20_000) : nil
            }
            .store(in: &bag)

        // any touch flips back to touch mode
        NotificationCenter.default.publisher(for: UIWindow.didBecomeKeyNotification)
            .sink { note in
                if let w = note.object as? UIWindow, w.windowLevel == .normal { CrowTouchWatcher.install(on: w) }
            }
            .store(in: &bag)
        for scene in UIApplication.shared.connectedScenes {
            for w in (scene as? UIWindowScene)?.windows ?? [] where w.windowLevel == .normal { CrowTouchWatcher.install(on: w) }
        }
    }

    // Crow's tab bar has no Apps/Tweaks tabs
    private var tabOrder: [LCTabIdentifier] {
        var order: [LCTabIdentifier] = [.crow]
        if DataManager.shared.model.multiLCStatus != 2 { order.append(.sources) }
        order.append(.settings)
        return order
    }

    private func switchTab(_ delta: Int) {
        guard let model = sharedModel, let i = tabOrder.firstIndex(of: model.selectedTab) else { return }
        let j = min(max(i + delta, 0), tabOrder.count - 1)
        guard j != i else { return }
        sideMenuOpen = false
        model.selectedTab = tabOrder[j]
        CrowFocusEngine.shared.settleSoon(resetFocus: true)
    }

    func handle(_ a: CrowPadAction) {
        let e = CrowFocusEngine.shared
        // first press after touch only reveals the ring
        if e.consumeFirstPress() { return }
        if sharedModel?.selectedTab == .crow, !sideMenuOpen, let h = homeHandler, h(a) { _ = e.consumeFirstPress(); return }
        switch a {
        case .up: e.move(.up)
        case .down: e.move(.down)
        case .left: e.move(.left)
        case .right: e.move(.right)
        case .confirm:
            e.activate()

        case .back:
            if sideMenuOpen { sideMenuOpen = false }
            else if !e.goBack(), let model = sharedModel, model.selectedTab != .crow {
                model.selectedTab = .crow
                e.settleSoon(resetFocus: true)
            }
        case .menu: sideMenuOpen.toggle()
        case .options: e.scrollToTop()
        case .tertiary: e.focusSearch()
        case .secondary: break
        case .tabPrev: switchTab(-1)
        case .tabNext: switchTab(1)
        case .pageUp: e.page(down: false)
        case .pageDown: e.page(down: true)
        }
    }
}

/// Library tab: the console Home, or the full library list opened from it.
struct CrowLibraryTab: View {
    @ObservedObject private var nav = CrowHomeNav.shared
    @ObservedObject private var sync = CrowSync.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if nav.showLibrary { CrowLibraryView() } else { CrowBigPictureHome() }
        }
        // save sync and its questions belong to the tab, whichever half is showing
        .task {
            await CrowStore.shared.refresh()
            CrowStore.shared.foldPlaytime()
            // the push after a game session happens here (LC's normal mode ends Crow while the game runs)
            await sync.syncAll(.launch)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                CrowStore.shared.foldPlaytime()
                Task { await sync.syncAll(.foreground) }
            }
        }
        .sheet(item: $sync.shownConflict) { item in
            CrowConflictSheet(item: item).environment(\.colorScheme, .dark)
        }
        .alert(deletedTitle, isPresented: Binding(get: { sync.deleted.first != nil }, set: { _ in })) {
            if let item = sync.deleted.first {
                Button("Download again") { Task { await sync.downloadAgain(item) } }
                Button("Stop syncing it", role: .destructive) { Task { await sync.stopSyncing(item) } }
            }
        } message: {
            Text("It is still in your storage. Nothing is deleted there.")
        }
    }

    private var deletedTitle: String {
        guard let item = sync.deleted.first else { return "" }
        return item.game.split == .folders ? "\"\(item.head.name)\" was deleted here" : "\(item.app.name) save was deleted here"
    }
}
