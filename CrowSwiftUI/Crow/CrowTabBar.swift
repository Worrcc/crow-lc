import SwiftUI
import UIKit

/// Floating pill tab bar (all iOS versions). Hidden while the keyboard is up.
struct CrowTabBar: View {
    @Binding var selection: LCTabIdentifier
    let showSources: Bool
    @Namespace private var pill
    @State private var keyboardUp = false
    @ObservedObject private var updates = CrowUpdateChecker.shared

    private var tabs: [(LCTabIdentifier, String, String)] {
        var t: [(LCTabIdentifier, String, String)] = [(.crow, "Library", "square.grid.2x2.fill")]
        if showSources { t.append((.sources, "lc.tabView.sources".loc, "tray")) }
        t.append((.settings, "lc.tabView.settings".loc, "gearshape"))
        return t
    }

    var body: some View {
        Group {
            if keyboardUp {
                EmptyView()
            } else {
                HStack(spacing: 0) {
                    ForEach(tabs, id: \.0) { tab in
                        let selected = selection == tab.0
                        Button { selection = tab.0 } label: {
                            VStack(spacing: 3) {
                                Image(systemName: tab.2).font(.system(size: 20))
                                    .overlay(alignment: .topTrailing) {
                                        if tab.0 == .settings && updates.showNotice {
                                            Circle().fill(Color.crowTeal).frame(width: 9, height: 9).offset(x: 5, y: -2)
                                                .accessibilityLabel("Update available")
                                        }
                                    }
                                Text(tab.1).font(.crowBody(11, weight: .semibold))
                            }
                            .foregroundColor(selected ? Color(uiColor: .crowTabTint) : .crowTextSecondary)
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .background(
                                ZStack {
                                    if selected {
                                        Capsule()
                                            .fill(Color(uiColor: .crowTabTint).opacity(0.18))
                                            .overlay(Capsule().stroke(Color(uiColor: .crowTabTint).opacity(0.35), lineWidth: 1).padding(.horizontal, 6))
                                            .padding(.horizontal, 6)
                                            .matchedGeometryEffect(id: "pill", in: pill)
                                    }
                                }
                            )
                            .contentShape(Rectangle())
                        }
                        .crowPress()
                        .accessibilityLabel(tab.1)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: selection)
                .frame(height: 66)
                .background(
                    Capsule().fill(Color.crowCard)
                        .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
                        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                )
                .frame(maxWidth: 360)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .task { await updates.check() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
    }
}
