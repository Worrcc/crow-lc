import SwiftUI
import UIKit

/// Lets a row read its on-screen frame at the moment of a long press (iOS 15 gives no touch location).
final class CrowFrameProbe {
    weak var view: UIView?
    var frame: CGRect { view.map { $0.convert($0.bounds, to: nil) } ?? .zero }
}

private struct CrowFrameProbeView: UIViewRepresentable {
    let probe: CrowFrameProbe
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        probe.view = v
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) { probe.view = uiView }
}

extension View {
    /// Long press that reports the view's global frame; runs alongside taps and swipes.
    func crowLongPress(_ action: @escaping (CGRect) -> Void) -> some View { modifier(CrowLongPressFrame(action: action)) }
}

private struct CrowLongPressFrame: ViewModifier {
    let action: (CGRect) -> Void
    @State private var probe = CrowFrameProbe()
    func body(content: Content) -> some View {
        content
            .background(CrowFrameProbeView(probe: probe))
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                action(probe.frame)
            })
    }
}

struct CrowRadialAction: Identifiable {
    let id = UUID()
    let symbol: String
    let label: String
    let tint: Color
    let run: () -> Void
}

private struct CrowBlur: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView { UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark)) }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}

/// Blurred, dimmed overlay with the pressed icon left lit; round actions pop out of the icon and fan to its right. Fills the screen, so local == global coordinates.
struct CrowRadialMenu: View {
    let anchor: CGRect
    let actions: [CrowRadialAction]
    let dismiss: () -> Void
    @State private var shown = false
    @State private var closing = false

    private let radius: CGFloat = 120
    private let step = 34.0 // degrees between actions
    private let iconSize: CGFloat = 58

    /// Plays the open animation backwards, then removes the overlay.
    private func close() {
        guard !closing else { return }
        closing = true
        shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { dismiss() }
    }

    var body: some View {
        GeometryReader { geo in
            // the row's icon centre; y clamped so the whole fan stays on screen
            let origin = CGPoint(x: anchor.minX + 45,
                                 y: min(max(anchor.midY, 190), geo.size.height - 250))
            let hole = CGRect(x: origin.x - iconSize / 2, y: origin.y - iconSize / 2, width: iconSize, height: iconSize)
            let n = Double(actions.count)
            ZStack {
                // blur and dim everything except the icon
                let dimmed = Path { p in
                    p.addRect(CGRect(origin: .zero, size: geo.size).insetBy(dx: -50, dy: -200))
                    p.addRoundedRect(in: hole, cornerSize: CGSize(width: 13, height: 13))
                }
                // blur is strongest next to the icon and fades out with distance
                CrowBlur()
                    .mask(dimmed.fill(style: FillStyle(eoFill: true)))
                    .mask(RadialGradient(colors: [.white.opacity(0.7), .white.opacity(0.35), .clear],
                                         center: UnitPoint(x: origin.x / geo.size.width, y: origin.y / geo.size.height),
                                         startRadius: 30, endRadius: 600))
                    .opacity(shown ? 1 : 0)
                    .animation(.easeOut(duration: 0.25), value: shown)
                dimmed
                    .fill(Color.black.opacity(0.35), style: FillStyle(eoFill: true))
                    .contentShape(Rectangle())
                    .opacity(shown ? 1 : 0)
                    .animation(.easeOut(duration: 0.25), value: shown)
                    .onTapGesture { close() }

                ForEach(Array(actions.enumerated()), id: \.element.id) { i, a in
                    let angle = (Double(i) - (n - 1) / 2) * step * .pi / 180
                    let end = CGPoint(x: origin.x + CGFloat(cos(angle)) * radius,
                                      y: origin.y + CGFloat(sin(angle)) * radius)
                    Button {
                        a.run()
                        close()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: a.symbol)
                                .font(.system(size: 22, weight: .medium))
                                .foregroundColor(a.tint)
                                .frame(width: 56, height: 56)
                                .background(Circle().fill(Color.crowCard))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                            Text(a.label)
                                .font(.crowBody(13, weight: .semibold, relativeTo: .caption))
                                .foregroundColor(a.tint)
                                .fixedSize()
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Capsule().fill(Color.black.opacity(0.55)))
                        }
                        // fixed width so the circle (not the label) sits on the arc point: frame centre is 49pt right of it
                        .frame(width: 154, alignment: .leading)
                    }
                    .crowPress()
                    .accessibilityLabel(a.label)
                    .scaleEffect(shown ? 1 : 0.3)
                    .opacity(shown ? 1 : 0)
                    .position(shown ? CGPoint(x: end.x + 49, y: end.y) : CGPoint(x: origin.x + 49, y: origin.y))
                    .animation(.spring(response: 0.32, dampingFraction: 0.72).delay(Double(shown ? i : actions.count - 1 - i) * 0.025), value: shown)
                }
            }
        }
        .ignoresSafeArea()
        .onAppear { shown = true }
        .accessibilityAddTraits(.isModal)
    }
}
