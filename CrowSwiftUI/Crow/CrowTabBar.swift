import SwiftUI
import UIKit

/// Floating pill tab bar (all iOS versions). Hidden while the keyboard is up.
struct CrowTabBar: View {
    @Binding var selection: LCTabIdentifier
    let showSources: Bool
    @Namespace private var pill
    @State private var keyboardUp = false
    @ObservedObject private var updates = CrowUpdateChecker.shared

    var floating = false
    @ObservedObject private var homeNav = CrowHomeNav.shared
    @State private var expanded = false

    private struct Item: Identifiable {
        let id: String
        let tab: LCTabIdentifier
        let library: Bool
        let title: String
        let symbol: String
    }

    private var items: [Item] {
        var t = [Item(id: "home", tab: .crow, library: false, title: "Home", symbol: "house.fill"),
                 Item(id: "library", tab: .crow, library: true, title: "Library", symbol: "books.vertical.fill")]
        if showSources { t.append(Item(id: "sources", tab: .sources, library: false, title: "lc.tabView.sources".loc, symbol: "tray.fill")) }
        t.append(Item(id: "settings", tab: .settings, library: false, title: "lc.tabView.settings".loc, symbol: "gearshape.fill"))
        return t
    }

    private func isSelected(_ item: Item) -> Bool {
        selection == item.tab && (item.tab != .crow || homeNav.showLibrary == item.library)
    }

    private func select(_ item: Item) {
        if item.tab == .crow { homeNav.showLibrary = item.library }
        selection = item.tab
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { expanded = false }
    }

    var body: some View {
        Group {
            if keyboardUp {
                EmptyView()
            } else if floating && !expanded {
                HStack(spacing: 4) {
                    Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { expanded = true } } label: {
                        Image(systemName: "line.3.horizontal").font(.system(size: 16, weight: .semibold))
                            .frame(width: 52, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Show navigation")
                    Image(systemName: "house.fill").font(.system(size: 20)).frame(width: 52, height: 44)
                        .accessibilityHidden(true)
                }
                .buttonStyle(.plain)
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .crowGlass(Capsule())
                .padding(.trailing, 20)
                .padding(.bottom, 8)
            } else {
                HStack(spacing: 0) {
                    ForEach(items) { item in
                        let selected = isSelected(item)
                        Button { select(item) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: item.symbol).font(.system(size: 19))
                                    .overlay(alignment: .topTrailing) {
                                        if item.tab == .settings && updates.showNotice {
                                            Circle().fill(Color.crowTeal).frame(width: 9, height: 9).offset(x: 5, y: -2)
                                                .accessibilityLabel("Update available")
                                        }
                                    }
                                Text(item.title).font(.crowBody(11, weight: .semibold))
                            }
                            .foregroundColor(selected ? .white : .white.opacity(0.65))
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(
                                ZStack {
                                    if selected {
                                        Capsule().fill(Color.white.opacity(0.16)).padding(.horizontal, 4)
                                            .matchedGeometryEffect(id: "pill", in: pill)
                                    }
                                }
                            )
                            .contentShape(Rectangle())
                        }
                        .crowPress()
                        .accessibilityLabel(item.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: selection)
                .frame(height: 60)
                .crowGlass(Capsule())
                .frame(maxWidth: 360)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: floating ? nil : .infinity)
        .task { await updates.check() }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
    }
}
