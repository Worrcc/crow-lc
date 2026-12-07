import SwiftUI
import UIKit

// Controller focus for the whole app. Instead of rewriting every screen, the engine walks the on-screen
// accessibility tree (what VoiceOver sees), moves a focus ring between the buttons it finds with spatial
// (Steam Big Picture style) navigation, and activates them with accessibilityActivate().
// shortcut: Menu/context-menu popovers and the iOS keyboard live outside this tree, so a pad can't drive them.

enum CrowDir { case up, down, left, right
    var vertical: Bool { self == .up || self == .down }
}

private struct CrowNode {
    let object: NSObject
    let frame: CGRect       // window coordinates
    let label: String
    let traits: UIAccessibilityTraits
}

/// Overlay window that never takes touches.
private final class CrowRingWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// The glowing focus rectangle drawn above everything, including sheets and alerts.
@MainActor
private final class CrowFocusRing {
    private var window: CrowRingWindow?
    private let ring = UIView()
    private var shown = false

    private func ensureWindow(for scene: UIWindowScene) {
        if let w = window, w.windowScene === scene { return }
        let w = CrowRingWindow(windowScene: scene)
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        w.rootViewController = vc
        w.windowLevel = UIWindow.Level.alert + 200
        w.backgroundColor = .clear
        w.isUserInteractionEnabled = false
        w.isHidden = false
        ring.isUserInteractionEnabled = false
        ring.backgroundColor = UIColor.white.withAlphaComponent(0.06)
        ring.layer.borderColor = UIColor.white.cgColor
        ring.layer.borderWidth = 3.5
        ring.layer.shadowColor = UIColor(red: 0.10, green: 0.62, blue: 1.0, alpha: 1).cgColor
        ring.layer.shadowRadius = 12
        ring.layer.shadowOpacity = 0.9
        ring.layer.shadowOffset = .zero
        ring.accessibilityElementsHidden = true
        ring.removeFromSuperview()
        vc.view.addSubview(ring)
        window = w
    }

    func show(_ frame: CGRect, scene: UIWindowScene?, animated: Bool) {
        guard let scene else { return }
        ensureWindow(for: scene)
        let target = frame.insetBy(dx: -5, dy: -5)
        let radius = min(18, target.height / 2)
        let apply = {
            self.ring.frame = target
            self.ring.layer.cornerRadius = radius
        }
        if !shown {
            ring.alpha = 0
            apply()
            ring.transform = CGAffineTransform(scaleX: 1.06, y: 1.06)
            UIView.animate(withDuration: 0.16) { self.ring.alpha = 1; self.ring.transform = .identity }
            let pulse = CABasicAnimation(keyPath: "shadowOpacity")
            pulse.fromValue = 0.95; pulse.toValue = 0.45; pulse.duration = 0.9
            pulse.autoreverses = true; pulse.repeatCount = .infinity
            ring.layer.add(pulse, forKey: "pulse")
            shown = true
        } else if animated {
            UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: apply)
        } else {
            apply()
        }
    }

    func hide() {
        guard shown else { return }
        shown = false
        ring.layer.removeAnimation(forKey: "pulse")
        UIView.animate(withDuration: 0.12) { self.ring.alpha = 0 }
    }

    /// Quick squeeze on confirm.
    func press() {
        guard shown else { return }
        UIView.animate(withDuration: 0.07, animations: { self.ring.transform = CGAffineTransform(scaleX: 0.95, y: 0.95) }) { _ in
            UIView.animate(withDuration: 0.12) { self.ring.transform = .identity }
        }
    }
}

@MainActor
final class CrowFocusEngine {
    static let shared = CrowFocusEngine()

    /// While set, only elements whose center is inside this rect can be focused (side menu open).
    var frameFilter: CGRect? { didSet { if frameFilter != oldValue { focusInitialSoon() } } }

    private let ring = CrowFocusRing()
    /// Names the current tab, so each tab/page remembers its own focused element.
    var contextProvider: (() -> String)?
    private var memory: [String: (label: String, frame: CGRect)] = [:]
    /// Explicit targets for SwiftUI buttons the accessibility walk does not list (see crowPadTarget).
    let padTargets = NSHashTable<CrowPadTargetView>.weakObjects()

    private func screenKey() -> String {
        let ctx = contextProvider?() ?? ""
        guard let root = appWindow()?.rootViewController else { return ctx }
        let top = topPresented(root) ?? root
        let page: UIViewController = deepestNav(top)?.topViewController ?? top
        return "\(ctx)|\(ObjectIdentifier(page).hashValue)"
    }
    /// Set while a screen (the console Home) handles the pad itself: no ring, no accessibility walking.
    var suspended = false { didSet { if suspended { ring.hide() } else if active { currentObject = nil; focusInitialSoon() } } }
    private(set) var active = false
    private var justActivated = false
    private var currentObject: NSObject?
    private var currentLabel = ""
    private var currentFrame: CGRect = .zero
    private var timer: Timer?
    private var tickCount = 0
    private var lostCount = 0
    private var keyboardUp = false

    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keyboardUp = true }
        }
        nc.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keyboardUp = false }
        }
    }

    // MARK: Activation

    /// Show or hide the ring (controller mode on/off).
    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        if on {
            currentObject = nil // drop focus remembered from before the pad took over
            justActivated = true
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            refreshOrInitial()
        } else {
            timer?.invalidate(); timer = nil
            ring.hide()
        }
    }

    /// True once after the ring was just revealed: the first pad press only shows focus, like Big Picture.
    func consumeFirstPress() -> Bool {
        guard justActivated else { return false }
        justActivated = false
        return true
    }

    // MARK: Windows and controllers

    private func appWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let wins = scenes.flatMap { $0.windows }.filter { !($0 is CrowRingWindow) && !$0.isHidden && $0.windowLevel == .normal }
        return wins.first(where: { $0.isKeyWindow }) ?? wins.first
    }

    private func topPresented(_ vc: UIViewController) -> UIViewController? {
        if let p = vc.presentedViewController, !p.isBeingDismissed { return topPresented(p) ?? p }
        for c in vc.children { if let r = topPresented(c) { return r } }
        return nil
    }

    /// A child controller whose view (or any parent) is invisible: a SwiftUI tab hidden with opacity(0).
    private func isHiddenVC(_ vc: UIViewController) -> Bool {
        var v = vc.viewIfLoaded
        while let x = v {
            if x.isHidden || x.alpha < 0.05 || x.layer.opacity < 0.05 { return true }
            v = x.superview
        }
        return false
    }

    private func deepestNav(_ vc: UIViewController) -> UINavigationController? {
        let kids: [UIViewController]
        if let tab = vc as? UITabBarController { kids = tab.selectedViewController.map { [$0] } ?? [] } else { kids = vc.children }
        for c in kids where !isHiddenVC(c) { if let n = deepestNav(c) { return n } }
        if let n = vc as? UINavigationController, n.viewControllers.count > 1 { return n }
        return nil
    }

    // MARK: Collecting focusable elements

    private func frame(of o: NSObject, window: UIWindow) -> CGRect? {
        if o.isAccessibilityElement {
            return window.convert(o.accessibilityFrame, from: window.screen.coordinateSpace)
        }
        if let v = o as? UIView { return v.convert(v.bounds, to: window) }
        return nil
    }

    private func nodes() -> [CrowNode] {
        guard let window = appWindow(), let rootVC = window.rootViewController else { return [] }
        let top = topPresented(rootVC) ?? rootVC
        var out: [CrowNode] = []
        walk(top.view, window: window, into: &out, depth: 0)
        for t in padTargets.allObjects where t.window === window && t.isDescendant(of: top.view) { consider(t, window: window, into: &out) }
        // drop duplicates (a control and its accessibility wrapper)
        var unique: [CrowNode] = []
        for n in out where !unique.contains(where: { abs($0.frame.midX - n.frame.midX) < 2 && abs($0.frame.midY - n.frame.midY) < 2 && abs($0.frame.width - n.frame.width) < 4 }) {
            unique.append(n)
        }
        return unique
    }

    private func walk(_ o: NSObject, window: UIWindow, into out: inout [CrowNode], depth: Int) {
        if depth > 80 || out.count > 500 { return }
        let view = o as? UIView
        // SwiftUI .opacity(0) lands on layer.opacity, not alpha: hidden tabs' UIKit nav-bar buttons stayed focusable
        if let v = view, v.isHidden || v.alpha < 0.05 || v.layer.opacity < 0.05 || !v.isUserInteractionEnabled || v.accessibilityElementsHidden { return }
        if o.isAccessibilityElement { consider(o, window: window, into: &out); return }
        if let els = o.accessibilityElements, !els.isEmpty {
            for case let e as NSObject in els { walk(e, window: window, into: &out, depth: depth + 1) }
            return
        }
        let count = o.accessibilityElementCount()
        if count > 0 && count != NSNotFound {
            for i in 0..<count { if let e = o.accessibilityElement(at: i) as? NSObject { walk(e, window: window, into: &out, depth: depth + 1) } }
            return
        }
        guard let v = view else { return }
        if v is UIControl { consider(v, window: window, into: &out) }
        for s in v.subviews { walk(s, window: window, into: &out, depth: depth + 1) }
    }

    /// The UIView that draws a node (the node itself, or the view its accessibility container chain ends in).
    private func ownerView(_ o: NSObject) -> UIView? {
        var owner = o as? UIView
        var container: Any? = o
        var hops = 0
        while owner == nil, hops < 12, let c = container as? NSObject {
            container = c.perform(NSSelectorFromString("accessibilityContainer"))?.takeUnretainedValue()
            owner = container as? UIView
            hops += 1
        }
        return owner
    }

    /// True when the view sits inside a scroll view that can scroll (so off-screen siblings are reachable by scrolling).
    private func inScrollable(_ owner: UIView?, frame: CGRect, window: UIWindow) -> Bool {
        var v = owner
        while let x = v {
            if let s = x as? UIScrollView, s.isScrollEnabled, canScroll(s, vertical: true) || canScroll(s, vertical: false) { return true }
            v = x.superview
        }
        return scrollerFor(frame, window: window) != nil
    }

    /// SwiftUI nodes hang off a hosting view that sits *above* its scroll view, so match by geometry:
    /// a scrollable view whose on-screen area lines up with the node on the axis it does not scroll along.
    private func scrollerFor(_ f: CGRect, window: UIWindow) -> UIScrollView? {
        scrollables(in: window).filter { s in
            let r = s.convert(s.bounds, to: window)
            return (canScroll(s, vertical: true) && f.maxX > r.minX && f.minX < r.maxX)
                || (canScroll(s, vertical: false) && f.maxY > r.minY && f.minY < r.maxY)
        }.min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    /// A node can sit inside a view whose *ancestor* is invisible (SwiftUI .opacity(0) on a hidden tab) or covered:
    /// walking down never sees that, so check the owner's whole superview chain and, for on-screen real UIKit
    /// views, that a touch at their centre would actually land on them.
    private func reachable(_ o: NSObject, owner: UIView?, visibleFrame: CGRect, window: UIWindow, onScreen: Bool) -> Bool {
        var v = owner
        while let x = v {
            if x.isHidden || x.alpha < 0.05 || x.layer.opacity < 0.05 { return false }
            v = x.superview
        }
        // pad targets sit behind their SwiftUI button on purpose, so a touch never lands on them
        if onScreen, let view = o as? UIView, !(view is CrowPadTargetView) {
            let p = CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)
            guard let hit = window.hitTest(p, with: nil), hit === view || hit.isDescendant(of: view) else { return false }
        }
        return true
    }

    private func consider(_ o: NSObject, window: UIWindow, into out: inout [CrowNode]) {
        let t = o.accessibilityTraits
        if t.contains(.notEnabled) { return }
        var ok = !t.isDisjoint(with: [.button, .link, .adjustable, .searchField, .keyboardKey])
        if let c = o as? UIControl { if !c.isEnabled { return }; ok = true }
        if o is UITextField || o is UITextView || o is UITableViewCell || o is UICollectionViewCell { ok = ok || !t.contains(.staticText) }
        // unlabeled SwiftUI nodes are layout/decoration leftovers (the stray empty boxes in the ring): never targets
        if !(o is UIControl), !(o is UITextField), !(o is UITextView), (o.accessibilityLabel ?? "").isEmpty, (o.accessibilityValue ?? "").isEmpty { return }
        guard ok, let f = frame(of: o, window: window), f.width >= 12, f.height >= 12 else { return }
        let visible = f.intersection(window.bounds)
        let onScreen = !visible.isNull && visible.width * visible.height >= f.width * f.height * 0.5
        let owner = ownerView(o)
        // off-screen elements inside a scrolling list still count: moving to one scrolls it into view
        if !onScreen && (frameFilter != nil || !inScrollable(owner, frame: f, window: window)) { return }
        if let filter = frameFilter, !filter.contains(CGPoint(x: f.midX, y: f.midY)) { return }
        guard reachable(o, owner: owner, visibleFrame: visible, window: window, onScreen: onScreen) else { return }
        out.append(CrowNode(object: o, frame: f, label: o.accessibilityLabel ?? "", traits: t))
    }

    // MARK: Choosing the next element

    private func rematch(_ ns: [CrowNode]) -> CrowNode? {
        guard currentObject != nil else { return nil }
        func dist(_ n: CrowNode) -> CGFloat { hypot(n.frame.midX - currentFrame.midX, n.frame.midY - currentFrame.midY) }
        if !currentLabel.isEmpty, let m = ns.filter({ $0.label == currentLabel }).min(by: { dist($0) < dist($1) }), dist(m) < 160 { return m }
        if let m = ns.min(by: { dist($0) < dist($1) }), dist(m) < 24 { return m }
        return nil
    }

    private func initial(_ ns: [CrowNode]) -> CrowNode? {
        guard let window = appWindow() else { return ns.first }
        if frameFilter != nil, let sel = ns.first(where: { $0.traits.contains(.selected) }) { return sel }
        // coming back to a screen: the element you left
        if frameFilter == nil, let m = memory[screenKey()],
           let hit = ns.filter({ $0.label == m.label }).min(by: { hypot($0.frame.midX - m.frame.midX, $0.frame.midY - m.frame.midY) < hypot($1.frame.midX - m.frame.midX, $1.frame.midY - m.frame.midY) }) { return hit }
        let h = window.bounds.height
        let body = ns.filter { $0.frame.midY < h * 0.88 && $0.frame.midY > 0 }
        // a pushed page opens on its main action (the biggest button), not on the back arrow
        if frameFilter == nil, let root = window.rootViewController, deepestNav(topPresented(root) ?? root) != nil,
           let big = body.filter({ $0.traits.contains(.button) }).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) { return big }
        return (body.isEmpty ? ns : body).min { a, b in
            let ra = (a.frame.minY / 30).rounded(), rb = (b.frame.minY / 30).rounded()
            return ra != rb ? ra < rb : a.frame.minX < b.frame.minX
        }
    }

    /// distance from a point to a candidate's extent on the cross axis (0 inside): wide buttons like Play are not penalised for their centre being far away
    private func span(_ p: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { p < lo ? lo - p : (p > hi ? p - hi : 0) }

    private func best(from c: CGRect, _ dir: CrowDir, in ns: [CrowNode], excluding: CrowNode?) -> CrowNode? {
        var bestNode: CrowNode?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for n in ns {
            if let e = excluding, e.object === n.object { continue }
            let f = n.frame
            let along: CGFloat, cross: CGFloat, overlaps: Bool, gap: CGFloat
            switch dir {
            case .right: along = f.midX - c.midX; gap = f.minX - c.maxX
                cross = span(c.midY, f.minY, f.maxY); overlaps = f.minY < c.maxY && f.maxY > c.minY
            case .left: along = c.midX - f.midX; gap = c.minX - f.maxX
                cross = span(c.midY, f.minY, f.maxY); overlaps = f.minY < c.maxY && f.maxY > c.minY
            case .down: along = f.midY - c.midY; gap = f.minY - c.maxY
                cross = span(c.midX, f.minX, f.maxX); overlaps = f.minX < c.maxX && f.maxX > c.minX
            case .up: along = c.midY - f.midY; gap = c.minY - f.maxY
                cross = span(c.midX, f.minX, f.maxX); overlaps = f.minX < c.maxX && f.maxX > c.minX
            }
            guard along > 2 else { continue }
            let score = max(0, gap) + along * 0.25 + cross * (overlaps ? 1.0 : 3.0)
            if score < bestScore { bestScore = score; bestNode = n }
        }
        return bestNode
    }

    // MARK: Focus

    private func focus(_ n: CrowNode, animated: Bool = true) {
        currentObject = n.object
        currentLabel = n.label
        currentFrame = n.frame
        lostCount = 0
        if frameFilter == nil, !n.label.isEmpty {
            if memory.count > 60 { memory.removeAll() }
            memory[screenKey()] = (n.label, n.frame)
        }
        guard !suspended else { return } // the Home draws its own focus
        NotificationCenter.default.post(name: .crowFocusChanged, object: nil, userInfo: ["label": n.label])
        guard let window = appWindow() else { return }
        reveal(n, window: window)
        ring.show(ringFrame(n.object, n.frame, window), scene: window.windowScene, animated: animated)
    }

    /// A toggle row's node covers the whole row; ring only the switch inside it.
    private func ringFrame(_ o: NSObject, _ f: CGRect, _ window: UIWindow) -> CGRect {
        guard o.accessibilityTraits.contains(.adjustable) || o is UISwitch || ownerView(o) != nil, f.width > 90 else { return f }
        func find(_ v: UIView) -> CGRect? {
            if v is UISwitch { let r = v.convert(v.bounds, to: window); return f.insetBy(dx: -2, dy: -2).contains(r) ? r : nil }
            for s in v.subviews { if let r = find(s) { return r } }
            return nil
        }
        guard let root = (o as? UIView) ?? ownerView(o), let r = find(root) else { return f }
        return r.insetBy(dx: -4, dy: -4)
    }

    private func refreshOrInitial() {
        let ns = nodes()
        if let cur = rematch(ns) { focus(cur, animated: false) } else if let i = initial(ns) { focus(i, animated: false) }
    }

    private func focusInitialSoon() {
        guard active else { return }
        currentObject = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.active, self.currentObject == nil else { return }
            if let i = self.initial(self.nodes()) { self.focus(i) }
        }
    }

    /// Call after anything that changes the screen (tab switch, push, dismiss).
    func settleSoon(resetFocus: Bool = false) {
        if resetFocus { currentObject = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.active else { return }
            self.refreshOrInitial()
        }
    }

    private func tick() {
        guard active, !suspended, let window = appWindow() else { return }
        tickCount += 1
        if tickCount % 15 == 0 {
            // slow path: re-resolve so stale accessibility nodes get replaced
            let ns = nodes()
            if let cur = rematch(ns) { focus(cur, animated: false); return }
            lostCount += 1
            if lostCount >= 2 { currentObject = nil; if let i = initial(ns) { focus(i, animated: false) } }
            return
        }
        if let o = currentObject, let f = frame(of: o, window: window), !f.isEmpty, f != currentFrame {
            currentFrame = f
            if frameFilter == nil, !currentLabel.isEmpty { memory[screenKey()] = (currentLabel, f) }
            ring.show(ringFrame(o, f, window), scene: window.windowScene, animated: false)
        }
    }

    // MARK: Pad actions

    func move(_ dir: CrowDir) {
        let ns = nodes()
        guard !ns.isEmpty else { return }
        guard let cur = rematch(ns) else { if let i = initial(ns) { focus(i) }; return }
        if cur.traits.contains(.adjustable), !dir.vertical {
            if dir == .right { cur.object.accessibilityIncrement() } else { cur.object.accessibilityDecrement() }
            return
        }
        if let next = best(from: cur.frame, dir, in: ns, excluding: cur) { focus(next); return }
        scrollStep(dir, from: cur)
    }

    func activate() {
        let ns = nodes()
        guard let cur = rematch(ns) else { if let i = initial(ns) { focus(i) }; return }
        ring.press()
        // the nav bar's back arrow: pop directly, its accessibilityActivate does not always fire
        if cur.frame.minX < 90, cur.frame.minY < 140, let v = ownerView(cur.object), v.crowInNavigationBar, goBack() { return }
        if cur.traits.contains(.searchField) || cur.object is UITextField || cur.object is UITextView {
            if !cur.object.accessibilityActivate(), let r = cur.object as? UIResponder { r.becomeFirstResponder() }
            return
        }
        if !cur.object.accessibilityActivate(), let c = cur.object as? UIControl { c.sendActions(for: .primaryActionTriggered) }
        settleSoon()
    }

    /// Back: close keyboard, then alert/sheet, then pop a navigation page. False = nothing left to close.
    func goBack() -> Bool {
        if keyboardUp {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            return true
        }
        guard let window = appWindow(), let root = window.rootViewController else { return false }
        if let top = topPresented(root) {
            if let alert = top as? UIAlertController,
               let cancel = alert.actions.first(where: { $0.style == .cancel })?.title,
               let n = nodes().first(where: { $0.label == cancel }) {
                _ = n.object.accessibilityActivate()
            } else {
                top.dismiss(animated: true)
            }
            settleSoon(resetFocus: true)
            return true
        }
        if let nav = deepestNav(root) {
            nav.popViewController(animated: true)
            settleSoon(resetFocus: true)
            return true
        }
        return false
    }

    /// Y: jump into the first search field on screen.
    func focusSearch() {
        let ns = nodes()
        if let s = ns.first(where: { $0.traits.contains(.searchField) || $0.object is UITextField }) { focus(s); activate() }
    }

    // MARK: Scrolling

    private func scrollables(in window: UIWindow) -> [UIScrollView] {
        var found: [UIScrollView] = []
        func dfs(_ v: UIView) {
            if v.isHidden || v.alpha < 0.05 { return }
            if let s = v as? UIScrollView, s.isScrollEnabled, s.convert(s.bounds, to: window).intersects(window.bounds) { found.append(s) }
            v.subviews.forEach(dfs)
        }
        guard let root = window.rootViewController else { return [] }
        dfs((topPresented(root) ?? root).view)
        return found
    }

    private func canScroll(_ s: UIScrollView, vertical: Bool) -> Bool {
        let i = s.adjustedContentInset
        return vertical ? s.contentSize.height > s.bounds.height - i.top - i.bottom + 1
                        : s.contentSize.width > s.bounds.width - i.left - i.right + 1
    }

    private func scrollTarget(vertical: Bool, near point: CGPoint?, window: UIWindow) -> UIScrollView? {
        if let p = point {
            var v: UIView? = window.hitTest(p, with: nil)
            while let x = v {
                if let s = x as? UIScrollView, s.isScrollEnabled, canScroll(s, vertical: vertical) { return s }
                v = x.superview
            }
        }
        return scrollables(in: window).filter { canScroll($0, vertical: vertical) }
            .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    private func clamped(_ s: UIScrollView, _ o: CGPoint) -> CGPoint {
        let i = s.adjustedContentInset
        let maxX = max(-i.left, s.contentSize.width - s.bounds.width + i.right)
        let maxY = max(-i.top, s.contentSize.height - s.bounds.height + i.bottom)
        return CGPoint(x: min(max(o.x, -i.left), maxX), y: min(max(o.y, -i.top), maxY))
    }

    /// Keep the focused element on screen inside every scroll view that holds it.
    private func reveal(_ n: CrowNode, window: UIWindow) {
        var scrollers: [UIScrollView] = []
        for start in [ownerView(n.object), window.hitTest(CGPoint(x: n.frame.midX, y: n.frame.midY), with: nil)] {
            var v = start
            while let x = v {
                if let s = x as? UIScrollView, s.isScrollEnabled, canScroll(s, vertical: true) || canScroll(s, vertical: false), !scrollers.contains(s) { scrollers.append(s) }
                v = x.superview
            }
        }
        if scrollers.isEmpty, let s = scrollerFor(n.frame, window: window) { scrollers = [s] }
        for s in scrollers { s.scrollRectToVisible(s.convert(n.frame, from: window).insetBy(dx: -24, dy: -24), animated: true) }
    }

    /// No element in that direction: scroll the list/shelf and focus what appears.
    private func scrollStep(_ dir: CrowDir, from cur: CrowNode) {
        guard let window = appWindow(),
              let s = scrollTarget(vertical: dir.vertical, near: CGPoint(x: cur.frame.midX, y: cur.frame.midY), window: window) else { return }
        let before = s.contentOffset
        var o = before
        let sign: CGFloat = (dir == .down || dir == .right) ? 1 : -1
        if dir.vertical { o.y += sign * s.bounds.height * 0.6 } else { o.x += sign * s.bounds.width * 0.6 }
        let target = clamped(s, o)
        guard abs(target.x - before.x) > 1 || abs(target.y - before.y) > 1 else { return }
        s.setContentOffset(target, animated: true)
        let virtual = cur.frame.offsetBy(dx: before.x - target.x, dy: before.y - target.y)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.active else { return }
            let ns = self.nodes()
            if let n = self.best(from: virtual, dir, in: ns, excluding: nil)
                ?? ns.min(by: { hypot($0.frame.midX - virtual.midX, $0.frame.midY - virtual.midY) < hypot($1.frame.midX - virtual.midX, $1.frame.midY - virtual.midY) }) {
                self.focus(n)
            }
        }
    }

    /// Right stick: continuous scroll. v uses GameController axes (up = +dy).
    func scroll(_ v: CGVector) {
        guard active, let window = appWindow() else { return }
        let vertical = abs(v.dy) >= abs(v.dx)
        let point = currentFrame.isEmpty ? nil : CGPoint(x: currentFrame.midX, y: currentFrame.midY)
        guard let s = scrollTarget(vertical: vertical, near: point, window: window) else { return }
        var o = s.contentOffset
        if vertical { o.y -= v.dy * 16 } else { o.x += v.dx * 16 }
        s.setContentOffset(clamped(s, o), animated: false)
    }

    /// LT/RT: one page.
    func page(down: Bool) {
        guard let window = appWindow(),
              let s = scrollTarget(vertical: true, near: currentFrame.isEmpty ? nil : CGPoint(x: currentFrame.midX, y: currentFrame.midY), window: window) else { return }
        var o = s.contentOffset
        o.y += (down ? 1 : -1) * s.bounds.height * 0.85
        s.setContentOffset(clamped(s, o), animated: true)
        settleSoon()
    }

    func scrollToTop() {
        guard let window = appWindow(), let s = scrollTarget(vertical: true, near: nil, window: window) else { return }
        s.setContentOffset(clamped(s, CGPoint(x: s.contentOffset.x, y: -s.adjustedContentInset.top)), animated: true)
        settleSoon(resetFocus: true)
    }
}

/// Invisible UIKit stand-in behind a SwiftUI button: the engine lists it directly and activates it, since pure
/// SwiftUI buttons inside a pushed ScrollView page (Play, Mods) never showed up in the accessibility walk.
/// Not an accessibility element itself, so VoiceOver still only sees the real button.
final class CrowPadTargetView: UIView {
    var action: () -> Void = {}
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { CrowFocusEngine.shared.padTargets.add(self) }
    }
    override func accessibilityActivate() -> Bool {
        guard !accessibilityTraits.contains(.notEnabled) else { return false }
        action()
        return true
    }
}

private struct CrowPadTarget: UIViewRepresentable {
    let label: String
    let enabled: Bool
    let action: () -> Void
    func makeUIView(context: Context) -> CrowPadTargetView {
        let v = CrowPadTargetView()
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: CrowPadTargetView, context: Context) {
        v.accessibilityLabel = label
        v.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        v.action = action
    }
}

extension View {
    /// Makes this button reachable and pressable with a controller; pass the button's own action and enabled state.
    func crowPadTarget(_ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        background(CrowPadTarget(label: label, enabled: enabled, action: action))
    }
}

extension Notification.Name {
    /// Posted whenever the focus ring lands on an element; userInfo["label"] is its accessibility label.
    static let crowFocusChanged = Notification.Name("crowFocusChanged")
}

private extension UIView {
    var crowInNavigationBar: Bool { var v: UIView? = self; while let x = v { if x is UINavigationBar { return true }; v = x.superview }; return false }
}
