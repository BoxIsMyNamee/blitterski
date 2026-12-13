import SwiftUI

/// Official Bluesky butterfly vector silhouette (`64 x 66` viewBox), mirrored symmetrically
/// so it stays razor-sharp even when scaled up to 45x during the launch zoom-through.
struct BlueskyButterflyShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 64.0
        let sy = rect.height / 66.0

        func pt(_ x: CGFloat, _ y: CGFloat, mirror: Bool = false) -> CGPoint {
            let rx = mirror ? (64.0 - x) : x
            return CGPoint(x: rect.minX + rx * sx, y: rect.minY + y * sy)
        }

        func addWing(to path: inout Path, mirror: Bool) {
            path.move(to: pt(13.873, 3.77, mirror: mirror))
            path.addCurve(
                to: pt(32.0, 26.3, mirror: mirror),
                control1: pt(21.21, 9.243, mirror: mirror),
                control2: pt(29.103, 20.342, mirror: mirror)
            )
            path.addLine(to: pt(32.0, 42.032, mirror: mirror))
            path.addCurve(
                to: pt(31.59, 42.89, mirror: mirror),
                control1: pt(32.0, 41.697, mirror: mirror),
                control2: pt(31.87, 42.075, mirror: mirror)
            )
            path.addCurve(
                to: pt(10.667, 50.76, mirror: mirror),
                control1: pt(30.078, 47.304, mirror: mirror),
                control2: pt(24.172, 64.532, mirror: mirror)
            )
            path.addCurve(
                to: pt(19.792, 34.068, mirror: mirror),
                control1: pt(3.556, 43.508, mirror: mirror),
                control2: pt(6.848, 36.257, mirror: mirror)
            )
            path.addCurve(
                to: pt(1.778, 25.138, mirror: mirror),
                control1: pt(12.387, 35.320, mirror: mirror),
                control2: pt(4.062, 33.251, mirror: mirror)
            )
            path.addCurve(
                to: pt(0.0, 6.488, mirror: mirror),
                control1: pt(1.12, 22.804, mirror: mirror),
                control2: pt(0.0, 8.431, mirror: mirror)
            )
            path.addCurve(
                to: pt(13.873, 3.77, mirror: mirror),
                control1: pt(0.0, -3.237, mirror: mirror),
                control2: pt(8.579, -0.18, mirror: mirror)
            )
            path.closeSubpath()
        }

        var path = Path()
        addWing(to: &path, mirror: false)
        addWing(to: &path, mirror: true)
        return path
    }
}

/// Bluesky-style launch splash overlay that masks the initial feed refresh,
/// then plays the signature anticipation dip + butterfly zoom-through reveal.
struct BootSplashOverlay: View {
    let isReady: Bool
    let onOutroStart: () -> Void
    let onComplete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var logoScale: CGFloat = 0.8
    @State private var logoOpacity: Double = 0
    @State private var bgOpacity: Double = 1
    @State private var wordmarkOpacity: Double = 0
    @State private var introFinished = false
    @State private var outroStarted = false
    @State private var timedOut = false

    private var isDark: Bool { colorScheme == .dark }

    private var bgGradient: LinearGradient {
        if isDark {
            return LinearGradient(
                colors: [Color(hex: "002861"), Color(hex: "001636")],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [Color(hex: "006AFF"), Color(hex: "0085FF")],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var butterflyColor: Color {
        // Matches Bluesky's Splash.tsx: during zoom-through, the butterfly expands to fill the screen.
        isDark ? Color(hex: "0F1824") : .white
    }

    var body: some View {
        ZStack {
            bgGradient
                .ignoresSafeArea()
                .opacity(bgOpacity)

            BlueskyButterflyShape()
                .fill(butterflyColor)
                .frame(width: 96, height: 99)
                .shadow(color: isDark ? Color(hex: "1DA1F2").opacity(0.35) : .clear, radius: 18)
                .scaleEffect(logoScale)
                .opacity(logoOpacity)

            VStack {
                Spacer()
                Text("Blitterski")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .tracking(0.4)
                    .foregroundStyle(.white.opacity(0.9))
                    .opacity(wordmarkOpacity)
                    .padding(.bottom, 44)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .allowsHitTesting(!outroStarted)
        .task {
            // Intro: butterfly & wordmark ease in quickly.
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.30)) {
                logoScale = 1.0
                logoOpacity = 1.0
                wordmarkOpacity = 1.0
            }
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            introFinished = true
            tryStartOutro()
        }
        .task {
            // Cap wait at 1.8s so slow X WebView loads never make the boot screen linger.
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            timedOut = true
            tryStartOutro()
        }
        .onChange(of: isReady) { ready in
            if ready { tryStartOutro() }
        }
    }

    private func tryStartOutro() {
        guard introFinished, (isReady || timedOut), !outroStarted else { return }
        outroStarted = true
        onOutroStart()

        if reduceMotion {
            withAnimation(.easeOut(duration: 0.28)) {
                bgOpacity = 0
                logoOpacity = 0
                wordmarkOpacity = 0
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                onComplete()
            }
            return
        }

        // Phase 1: quick Bluesky anticipation dip (1.0 -> 0.8) + fade wordmark.
        withAnimation(.easeOut(duration: 0.09)) {
            logoScale = 0.8
            wordmarkOpacity = 0
        }

        // Phase 2: signature butterfly zoom-through (0.8 -> 45x) while splash fades out.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 85_000_000)
            withAnimation(.timingCurve(0.55, 0.055, 0.675, 0.19, duration: 0.48)) {
                logoScale = 45.0
            }
            withAnimation(.easeIn(duration: 0.26).delay(0.10)) {
                bgOpacity = 0
                logoOpacity = 0
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            onComplete()
        }
    }
}
