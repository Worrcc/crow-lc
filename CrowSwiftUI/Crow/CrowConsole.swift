import SwiftUI
import UIKit
import CrowSyncCore

// Building blocks of the console-style Home: glass, art with placeholders, skeletons, toast, swipe to dismiss.

/// Apple's continuous (squircle) corner.
func crowSquircle(_ radius: CGFloat) -> RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

private struct CrowGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(shape.fill(Color.crowCard)).overlay(shape.strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(shape.fill(.ultraThinMaterial))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.08), .white.opacity(0.2)],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 1))
        }
    }
}

extension View {
    func crowGlass<S: InsettableShape>(_ shape: S) -> some View { modifier(CrowGlass(shape: shape)) }
}

// MARK: - BlurHash

/// Decoder for https://blurha.sh strings: the placeholder shown until the real art has loaded.
enum CrowBlurHash {
    private static let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~")

    static func image(_ hash: String, width: Int = 32, height: Int = 24) -> UIImage? {
        let chars = Array(hash)
        guard chars.count >= 6 else { return nil }
        func value(_ range: Range<Int>) -> Int? {
            var total = 0
            for c in chars[range] {
                guard let i = digits.firstIndex(of: c) else { return nil }
                total = total * 83 + i
            }
            return total
        }
        guard let flag = value(0..<1), let quantised = value(1..<2) else { return nil }
        let nx = flag % 9 + 1, ny = flag / 9 + 1
        guard chars.count == 4 + 2 * nx * ny else { return nil }
        let maximum = Double(quantised + 1) / 166
        func linear(_ v: Int) -> Double {
            let s = Double(v) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        func srgb(_ v: Double) -> UInt8 {
            let c = max(0, min(1, v))
            return UInt8((c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055) * 255 + 0.5)
        }
        func signedSquare(_ v: Int) -> Double {
            let x = (Double(v) - 9) / 9
            return x * abs(x) * maximum
        }
        var colours: [(Double, Double, Double)] = []
        for i in 0..<(nx * ny) {
            if i == 0 {
                guard let dc = value(2..<6) else { return nil }
                colours.append((linear(dc >> 16), linear((dc >> 8) & 255), linear(dc & 255)))
            } else {
                guard let ac = value((4 + i * 2)..<(6 + i * 2)) else { return nil }
                colours.append((signedSquare(ac / 361), signedSquare((ac / 19) % 19), signedSquare(ac % 19)))
            }
        }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                var r = 0.0, g = 0.0, b = 0.0
                for j in 0..<ny {
                    for i in 0..<nx {
                        let basis = cos(Double.pi * Double(x * i) / Double(width)) * cos(Double.pi * Double(y * j) / Double(height))
                        let c = colours[i + j * nx]
                        r += c.0 * basis; g += c.1 * basis; b += c.2 * basis
                    }
                }
                let o = (x + y * width) * 4
                pixels[o] = srgb(r); pixels[o + 1] = srgb(g); pixels[o + 2] = srgb(b)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Art

private let crowShippedApps: [String: CrowAppEntry] = {
    guard let url = Bundle.main.url(forResource: "apps", withExtension: "json"), let data = try? Data(contentsOf: url),
          let manifest = try? JSONDecoder().decode(CrowManifest.self, from: data) else { return [:] }
    return Dictionary(manifest.apps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
}()

/// Manifest art, falling back to what this build ships for the same id (an older hosted manifest lacks it).
func crowArtwork(_ app: CrowAppEntry) -> (url: URL?, hash: String?) {
    let shipped = crowShippedApps[app.id]
    return (app.hero ?? shipped?.hero ?? app.screenshots?.first, app.blurhash ?? shipped?.blurhash)
}

@MainActor
enum CrowArtCache {
    private static let cache = NSCache<NSURL, UIImage>()
    private static var loading: [URL: Task<UIImage?, Never>] = [:]

    static func cached(_ url: URL?) -> UIImage? { url.flatMap { cache.object(forKey: $0 as NSURL) } }

    /// Also the pre-render step: Home calls this for the tiles next to the focused one.
    @discardableResult
    static func load(_ url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        if let running = loading[url] { return await running.value }
        let task = Task<UIImage?, Never> {
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            return UIImage(data: data)
        }
        loading[url] = task
        let image = await task.value
        loading[url] = nil
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }
}

/// Remote art: blurhash (or skeleton) first, then the picture fades in.
struct CrowArt: View {
    let url: URL?
    var hash: String? = nil
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image = image ?? CrowArtCache.cached(url) {
                Color.clear.overlay(Image(uiImage: image).resizable().scaledToFill()).clipped().transition(.opacity)
            } else if let hash, let blur = CrowBlurHash.image(hash) {
                Image(uiImage: blur).resizable()
            } else if url != nil && !failed {
                CrowSkeleton()
            } else {
                LinearGradient(colors: [Color(crowHex: 0x39436F), Color(crowHex: 0x141A2C)], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .task(id: url) {
            image = nil
            failed = false
            guard let url else { return }
            let loaded = await CrowArtCache.load(url)
            withAnimation(.easeOut(duration: 0.3)) { image = loaded }
            failed = loaded == nil
        }
        .accessibilityHidden(true)
    }
}

struct CrowSkeleton: View {
    @State private var phase = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            Color.white.opacity(0.08)
                .overlay {
                    if !reduceMotion {
                        LinearGradient(colors: [.clear, .white.opacity(0.1), .clear], startPoint: .leading, endPoint: .trailing)
                            .offset(x: phase ? geo.size.width : -geo.size.width)
                    }
                }
                .clipped()
        }
        .onAppear { withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) { phase = true } }
        .accessibilityHidden(true)
    }
}

// MARK: - Gestures and toast

private struct CrowSwipeDismiss: ViewModifier {
    let axis: Axis
    let action: () -> Void
    // GestureState snaps back even when a scroll view cancels the drag
    @GestureState private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .offset(x: axis == .horizontal ? offset : 0, y: axis == .vertical ? offset : 0)
            .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
                .updating($offset) { g, state, _ in state = axis == .vertical ? max(0, g.translation.height) : g.translation.width }
                .onEnded { g in
                    let end = axis == .vertical ? g.predictedEndTranslation.height : abs(g.predictedEndTranslation.width)
                    if end > 120 { action() }
                })
    }
}

extension View {
    func crowSwipeToDismiss(_ axis: Axis, action: @escaping () -> Void) -> some View {
        modifier(CrowSwipeDismiss(axis: axis, action: action))
    }
}

struct CrowUndoToast: View {
    let text: String
    let undo: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Text(text).font(.system(size: 15, weight: .semibold)).foregroundColor(.white).lineLimit(1)
            Button(action: undo) {
                Text("Undo").font(.system(size: 15, weight: .bold)).foregroundColor(.black)
                    .padding(.horizontal, 18).frame(minHeight: 36)
                    .background(Capsule().fill(Color.white))
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 20).padding(.trailing, 6).padding(.vertical, 2)
        .crowGlass(Capsule())
        .crowSwipeToDismiss(.horizontal, action: dismiss)
    }
}

// MARK: - Backdrop

struct CrowStarfield: View {
    var body: some View {
        Canvas { context, size in
            // fixed pseudo-random field, the same on every draw
            var seed: UInt64 = 4
            func random() -> Double {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Double(seed >> 33) / Double(1 << 31)
            }
            for _ in 0..<80 {
                let x = random() * size.width, y = random() * size.height, d = 1 + random() * 4
                context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)), with: .color(.white.opacity(0.2 + random() * 0.5)))
            }
        }
        .background(Color.black)
        .accessibilityHidden(true)
    }
}

// MARK: - Console art

/// Isometric console for the emulator shelf, drawn in a 400x400 box.
struct CrowConsoleArt: View {
    let system: CrowEmuSystem

    private var colours: (Color, Color, Color) {
        switch system {
        case .gba, .gb, .gbc: return (Color(crowHex: 0x8FE6CF), Color(crowHex: 0x4CAE93), Color(crowHex: 0x35886F))
        case .nes, .snes: return (Color(crowHex: 0x6CB2FF), Color(crowHex: 0x3F7FD0), Color(crowHex: 0x2F62A8))
        case .nds: return (Color(crowHex: 0xE8E8EE), Color(crowHex: 0xB9BAC4), Color(crowHex: 0x90919C))
        case .n64: return (Color(crowHex: 0x565A63), Color(crowHex: 0x383B42), Color(crowHex: 0x26282D))
        }
    }

    private var handheld: Bool { system != .nes && system != .snes && system != .n64 }

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height) / 400
            context.translateBy(x: (size.width - 400 * s) / 2, y: (size.height - 400 * s) / 2)
            context.scaleBy(x: s, y: s)

            func box(_ cx: Double, _ cy: Double, _ a: Double, _ b: Double, _ h: Double, _ c: (Color, Color, Color)) {
                func point(_ u: Double, _ v: Double, _ z: Double) -> CGPoint {
                    CGPoint(x: cx + (u - v) * 0.866, y: cy + (u + v) * 0.5 - z)
                }
                let faces: [([CGPoint], Color)] = [
                    ([point(-a, -b, h), point(a, -b, h), point(a, b, h), point(-a, b, h)], c.0),
                    ([point(-a, b, h), point(a, b, h), point(a, b, 0), point(-a, b, 0)], c.1),
                    ([point(a, -b, h), point(a, b, h), point(a, b, 0), point(a, -b, 0)], c.2),
                ]
                for (points, colour) in faces {
                    var path = Path()
                    path.addLines(points)
                    path.closeSubpath()
                    context.fill(path, with: .color(colour))
                    context.stroke(path, with: .color(colour), style: StrokeStyle(lineWidth: 12, lineJoin: .round))
                }
            }

            let dark = (Color(crowHex: 0x3A3F48), Color(crowHex: 0x23262C), Color(crowHex: 0x17191D))
            if handheld {
                box(200, 200, 150, 75, 50, colours)
                var face = context
                face.concatenate(CGAffineTransform(a: 0.866, b: 0.5, c: -0.866, d: 0.5, tx: 200, ty: 150))
                face.fill(Path(roundedRect: CGRect(x: -60, y: -48, width: 120, height: 96), cornerRadius: 8), with: .color(Color(crowHex: 0x20252B)))
                var cross = Path()
                cross.addRect(CGRect(x: -118, y: -12, width: 42, height: 14))
                cross.addRect(CGRect(x: -104, y: -26, width: 14, height: 42))
                face.fill(cross, with: .color(Color(crowHex: 0x222222)))
                face.fill(Path(ellipseIn: CGRect(x: 89, y: -25, width: 22, height: 22)), with: .color(Color(crowHex: 0x222222)))
                face.fill(Path(ellipseIn: CGRect(x: 111, y: 1, width: 22, height: 22)), with: .color(Color(crowHex: 0x222222)))
            } else {
                box(200, 215, 135, 90, 52, colours)
                box(200, 150, 82, 40, 14, (colours.1, colours.1, colours.2))
                box(200, 148, 65, 22, 120, dark)
                var label = context
                label.concatenate(CGAffineTransform(a: 0.866, b: 0.5, c: 0, d: 1, tx: 125, ty: 35))
                label.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: 92, height: 76), cornerRadius: 6), with: .color(Color(crowHex: 0xA9D3FF)))
            }
        }
        .accessibilityHidden(true)
    }
}
