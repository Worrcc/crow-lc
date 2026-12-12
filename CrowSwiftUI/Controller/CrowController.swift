import Combine
import GameController
import QuartzCore
import SwiftUI
import UIKit

enum CrowPadAction: Equatable {
    case up, down, left, right, confirm, back, menu, options, secondary, tertiary, tabPrev, tabNext, pageUp, pageDown
}

enum CrowPadKind: Equatable { case xbox, playstation, nintendo, generic }
enum CrowInputMode: Equatable { case touch, controller }
enum CrowPadEvent: Equatable { case connected(String), disconnected(String) }
enum CrowGlyph { case confirm, back, secondary, tertiary, menu, options, tabPrev, tabNext }

@MainActor
final class CrowController: ObservableObject {
    static let shared = CrowController()

    @Published private(set) var isConnected = false
    @Published private(set) var name = ""
    @Published private(set) var kind: CrowPadKind = .generic
    @Published private(set) var inputMode: CrowInputMode = .touch
    @Published var lastEvent: CrowPadEvent?
    var onAction: ((CrowPadAction) -> Void)?
    var onScroll: ((CGVector) -> Void)?

    private var started = false
    private var observers: [NSObjectProtocol] = []
    private var controllers: [ObjectIdentifier: GCController] = [:]
    private var triggerPressed: [ObjectIdentifier: [Bool]] = [:]
    private var navigationAction: CrowPadAction?
    private var navigationTimer: Timer?
    private var scrollVector = CGVector.zero
    private var displayLink: CADisplayLink?

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        GCController.shouldMonitorBackgroundEvents = false
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            Task { @MainActor in self?.connect(controller) }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            Task { @MainActor in self?.disconnect(controller) }
        })
        GCController.controllers().forEach(connect)
    }

    func noteTouch() { inputMode = .touch }

    func label(_ glyph: CrowGlyph) -> String {
        switch glyph {
        case .confirm: return kind == .playstation ? "✕" : kind == .nintendo ? "B" : "A"
        case .back: return kind == .playstation ? "○" : kind == .nintendo ? "A" : "B"
        case .secondary: return kind == .playstation ? "□" : kind == .nintendo ? "Y" : "X"
        case .tertiary: return kind == .playstation ? "△" : kind == .nintendo ? "X" : "Y"
        case .menu: return "≡"
        case .options: return "⧉"
        case .tabPrev: return kind == .playstation ? "L1" : "LB"
        case .tabNext: return kind == .playstation ? "R1" : "RB"
        }
    }

    private func connect(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard controllers[id] == nil else { return }
        controllers[id] = controller
        triggerPressed[id] = [false, false]
        controller.extendedGamepad?.valueChangedHandler = { [weak self, weak controller] _, _ in
            guard let self, let controller else { return }
            Task { @MainActor in self.updateAxes(controller) }
        }
        if let pad = controller.extendedGamepad {
            bind(pad.buttonA, to: .confirm)
            bind(pad.buttonB, to: .back)
            bind(pad.buttonX, to: .secondary)
            bind(pad.buttonY, to: .tertiary)
            bind(pad.buttonMenu, to: .menu)
            if let options = pad.buttonOptions { bind(options, to: .options) }
            bind(pad.leftShoulder, to: .tabPrev)
            bind(pad.rightShoulder, to: .tabNext)
            bindTrigger(pad.leftTrigger, controller: controller, index: 0, action: .pageUp)
            bindTrigger(pad.rightTrigger, controller: controller, index: 1, action: .pageDown)
        }
        isConnected = true
        name = controller.vendorName ?? controller.productCategory
        kind = Self.kind(for: controller)
        lastEvent = .connected(name)
    }

    private func disconnect(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard controllers.removeValue(forKey: id) != nil else { return }
        triggerPressed.removeValue(forKey: id)
        navigationTimer?.invalidate()
        navigationTimer = nil
        navigationAction = nil
        scrollVector = .zero
        displayLink?.invalidate()
        displayLink = nil
        isConnected = !controllers.isEmpty
        if let remaining = controllers.values.first {
            name = remaining.vendorName ?? remaining.productCategory
            kind = Self.kind(for: remaining)
        } else {
            name = ""
            kind = .generic
        }
        lastEvent = .disconnected(controller.vendorName ?? controller.productCategory)
    }

    private func bind(_ button: GCControllerButtonInput, to action: CrowPadAction) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor in self?.press(action) }
        }
    }

    private func bindTrigger(_ trigger: GCControllerButtonInput, controller: GCController, index: Int, action: CrowPadAction) {
        trigger.valueChangedHandler = { [weak self, weak controller] _, value, _ in
            guard let self, let controller else { return }
            Task { @MainActor in
                let id = ObjectIdentifier(controller)
                let pressed = value >= 0.6
                guard self.triggerPressed[id]?[index] != pressed else { return }
                var states = self.triggerPressed[id] ?? [false, false]
                states[index] = pressed
                self.triggerPressed[id] = states
                if pressed { self.press(action) }
            }
        }
    }

    private func updateAxes(_ controller: GCController) {
        guard controllers[ObjectIdentifier(controller)] != nil, let pad = controller.extendedGamepad else { return }
        // hysteresis: engage at 0.5, hold until it falls under 0.3, so a stick near the edge doesn't flicker
        let threshold: Float = navigationAction == nil ? 0.5 : 0.3
        let x = pad.dpad.xAxis.value + (abs(pad.leftThumbstick.xAxis.value) >= threshold ? pad.leftThumbstick.xAxis.value : 0)
        let y = pad.dpad.yAxis.value + (abs(pad.leftThumbstick.yAxis.value) >= threshold ? pad.leftThumbstick.yAxis.value : 0)
        let direction: CrowPadAction?
        if abs(x) > abs(y), abs(x) > 0 { direction = x < 0 ? .left : .right }
        else if abs(y) > 0 { direction = y < 0 ? .down : .up }
        else { direction = nil }
        if direction != navigationAction {
            navigationTimer?.invalidate()
            navigationTimer = nil
            navigationAction = direction
            if let direction {
                press(direction)
                scheduleNavigationRepeat(after: 0.4)
            }
        }

        let right = pad.rightThumbstick
        let sx = abs(right.xAxis.value) > 0.15 ? right.xAxis.value : 0
        let sy = abs(right.yAxis.value) > 0.15 ? right.yAxis.value : 0
        if sx != 0 || sy != 0 { inputMode = .controller }
        scrollVector = CGVector(dx: CGFloat(sx), dy: CGFloat(sy))
        if sx == 0 && sy == 0 {
            displayLink?.invalidate()
            displayLink = nil
        } else if displayLink == nil {
            displayLink = CADisplayLink(target: self, selector: #selector(scrollTick))
            displayLink?.add(to: .main, forMode: .common)
        }
    }

    private func scheduleNavigationRepeat(after delay: TimeInterval) {
        guard navigationAction != nil else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, let action = self.navigationAction else { return }
                self.press(action)
                self.scheduleNavigationRepeat(after: 0.12)
            }
        }
        navigationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func press(_ action: CrowPadAction) {
        inputMode = .controller
        onAction?(action)
    }

    @objc private func scrollTick() { onScroll?(scrollVector) }

    private static func kind(for controller: GCController) -> CrowPadKind {
        let identity = "\(controller.productCategory) \(controller.vendorName ?? "")".lowercased()
        if identity.contains("dualsense") || identity.contains("dualshock") || identity.contains("playstation") { return .playstation }
        if identity.contains("xbox") { return .xbox }
        if identity.contains("switch") || identity.contains("pro controller") || identity.contains("joy-con") { return .nintendo }
        return .generic
    }
}

final class CrowTouchWatcher: NSObject, UIGestureRecognizerDelegate {
    static func install(on window: UIWindow) {
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is CrowTouchGestureRecognizer }) else { return }
        let recognizer = CrowTouchGestureRecognizer()
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delegate = shared
        window.addGestureRecognizer(recognizer)
    }

    private static let shared = CrowTouchWatcher()

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if Thread.isMainThread { CrowController.shared.noteTouch() }
        else { DispatchQueue.main.async { CrowController.shared.noteTouch() } }
        return false
    }
}

private final class CrowTouchGestureRecognizer: UIGestureRecognizer {}
