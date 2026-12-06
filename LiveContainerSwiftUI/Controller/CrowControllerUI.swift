import SwiftUI

@MainActor
struct CrowHintBar: View {
    @ObservedObject private var controller = CrowController.shared
    @State private var targets = 0

    var body: some View {
        HStack(spacing: 18) {
            hint(.confirm, "Select")
            hint(.back, "Back")
            hint(.menu, "Menu")
            HStack(spacing: 6) {
                glyph(.tabPrev)
                glyph(.tabNext)
                Text("Switch tab").font(.caption).foregroundColor(.crowDim)
            }
            Text("\(targets)").font(.system(size: 10)).foregroundColor(.crowDim.opacity(0.6)) // focus targets found (debug)
        }
        .onReceive(NotificationCenter.default.publisher(for: .crowFocusDebug)) { targets = ($0.userInfo?["count"] as? Int) ?? 0 }
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Color.crowPanel.opacity(0.92).ignoresSafeArea(edges: .bottom))
        .accessibilityHidden(true) // decoration only: never a focus candidate
    }

    private func hint(_ value: CrowGlyph, _ title: String) -> some View {
        HStack(spacing: 7) {
            glyph(value)
            Text(title).font(.caption).foregroundColor(.crowDim)
        }
    }

    @ViewBuilder
    private func glyph(_ value: CrowGlyph) -> some View {
        let text = controller.label(value)
        if value == .tabPrev || value == .tabNext {
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.crowText)
                .frame(width: 29, height: 22)
                .background(Color.crowCard)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
        } else {
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.crowText)
                .frame(width: 22, height: 22)
                .background(Color.crowCard)
                .clipShape(Circle())
                .accessibilityHidden(true)
        }
    }
}

@MainActor
struct CrowSideMenu: View {
    @Binding var isOpen: Bool
    @ObservedObject var sharedModel: SharedModel

    private var items: [(LCTabIdentifier, String, String)] {
        // Sources does not exist in a secondary LiveContainer
        let all: [(LCTabIdentifier, String, String)] = [
        (.crow, "Home", "house.fill"),
        (.sources, "Sources", "books.vertical"),
        (.settings, "Settings", "gearshape.fill")
        ]
        let secondary = DataManager.shared.model.multiLCStatus == 2
        return all.filter { !secondary || $0.0 != .sources }
    }

    var body: some View {
        GeometryReader { geometry in
            // Mounted only while open: a closed menu must not dim the screen or offer hidden focus targets.
            ZStack(alignment: .leading) {
                if isOpen {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { close() }
                        .accessibilityHidden(true)
                        .transition(.opacity)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("CROW")
                            .font(.caption.weight(.bold))
                            .tracking(2)
                            .foregroundColor(.crowDim)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 18)
                        ForEach(items.indices, id: \.self) { index in
                            let item = items[index]
                            Button {
                                sharedModel.selectedTab = item.0
                                close()
                            } label: {
                                HStack(spacing: 16) {
                                    Image(systemName: item.2)
                                        .font(.system(size: 21, weight: .semibold))
                                        .frame(width: 28)
                                    Text(item.1).font(.system(size: 19, weight: .semibold))
                                    Spacer()
                                }
                                .foregroundColor(sharedModel.selectedTab == item.0 ? .white : .crowText)
                                .padding(.horizontal, 20)
                                .frame(height: 56)
                                .background(sharedModel.selectedTab == item.0 ? Color.crowCard : .clear)
                                .overlay(alignment: .leading) {
                                    if sharedModel.selectedTab == item.0 {
                                        Color.crowBlue.frame(width: 4)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.1)
                            .accessibilityAddTraits(sharedModel.selectedTab == item.0 ? .isSelected : [])
                        }
                        Spacer()
                    }
                    .padding(.top, 42)
                    .frame(width: min(300, geometry.size.width * 0.85),
                           height: geometry.size.height)
                    .background(Color.crowPanel)
                    .transition(.move(edge: .leading))
                }
            }
            .animation(.easeOut(duration: 0.2), value: isOpen)
        }
        .ignoresSafeArea()
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.2)) { isOpen = false }
    }
}

@MainActor
struct CrowToast: View {
    @ObservedObject private var controller = CrowController.shared
    @State private var visibleEvent: CrowPadEvent?

    var body: some View {
        Group {
            if let event = visibleEvent {
                HStack(spacing: 9) {
                    Image(systemName: "gamecontroller.fill")
                    Text(message(for: event)).font(.subheadline.weight(.semibold))
                }
                .foregroundColor(.crowText)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(Capsule().fill(Color.crowPanel.opacity(0.96)))
                .overlay(Capsule().stroke(Color.crowCardEdge, lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                .padding(.top, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: controller.lastEvent) { event in show(event) }
        .onAppear { show(controller.lastEvent) }
    }

    private func show(_ event: CrowPadEvent?) {
        guard let event else { return }
        withAnimation(.easeOut(duration: 0.2)) { visibleEvent = event }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard controller.lastEvent == event else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                visibleEvent = nil
                controller.lastEvent = nil
            }
        }
    }

    private func message(for event: CrowPadEvent) -> String {
        switch event {
        case .connected(let name): return "\(name) connected"
        case .disconnected(let name): return "\(name) disconnected"
        }
    }
}

@MainActor
struct CrowControllerChrome: View {
    @Binding var sideMenuOpen: Bool
    @ObservedObject var sharedModel: SharedModel
    @ObservedObject private var controller = CrowController.shared

    var body: some View {
        ZStack {
            CrowSideMenu(isOpen: $sideMenuOpen, sharedModel: sharedModel)
            CrowToast()
            if controller.isConnected && controller.inputMode == .controller {
                VStack {
                    Spacer()
                    CrowHintBar()
                }
                .allowsHitTesting(false)
            }
        }
    }
}
