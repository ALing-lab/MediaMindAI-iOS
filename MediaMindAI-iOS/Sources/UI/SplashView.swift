import SwiftUI
import AVFoundation

enum SplashTransition {
    static let duration: TimeInterval = 0.6
    static let dip = (offset: CGFloat(0.0075), duration: 0.1)
    static let rise = (offset: CGFloat(-0.06), duration: duration - dip.duration)
}

/// 双 M 停留 0.3 秒，淡去与扶正 1.2 秒，退行展开 1.9 秒，开屏与主页交叉淡化 0.6 秒。
public struct SplashView: View {
    public let onDone: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var revealingHome = false
    @State private var finished = false

    public init(onDone: @escaping @MainActor () -> Void) {
        self.onDone = onDone
    }

    private var isDark: Bool {
        switch AppSettings.shared.themeMode {
        case .dark: return true
        case .light: return false
        case .system: return colorScheme == .dark
        }
    }
    private var bgColor: Color {
        isDark ? Color(white: 31 / 255.0) : .white
    }

    private var videoURL: URL? {
        let name = isDark ? "splash_dark" : "splash_light"
        return Bundle.main.url(forResource: name, withExtension: "mp4")
    }

    public var body: some View {
        let url = videoURL
        GeometryReader { proxy in
            let size = proxy.size
            let width = min(size.width, size.height * 1.6)
            ZStack {
                bgColor
                ZStack {
                    if let url, !revealingHome {
                        SplashVideoPlayerView(url: url) { revealHome() }
                            .id(url)
                            .transition(.identity)
                    } else {
                        // 与片尾共用字标、中心和宽度。素材缺失时仅展示静态字标。
                        SplashWordmark(dark: isDark, travelHeight: revealingHome ? size.height : 0)
                            .frame(width: width * 1032 / 1920, height: width / 1.6)
                            .transition(.identity)
                    }
                }
                .frame(width: width, height: width / 1.6)
                .position(x: size.width / 2, y: size.height / 2)
            }
        }
        // 背景和字标整体淡出，底下的真实主页和底栏同步显现。
        .compositingGroup()
        .opacity(revealingHome ? 0 : 1)
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .overlay {
            Button(action: finish) {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("跳过开屏")
            .ignoresSafeArea()
        }
        .task(id: url) {
            do { try await Task.sleep(for: url == nil ? .milliseconds(500) : .seconds(6)) }
            catch { return }
            finish()
        }
        .onChange(of: scenePhase) { old, phase in
            if phase == .background || old == .active { finish() }
        }
    }

    private func revealHome() {
        guard !finished, !revealingHome else { return }
        withAnimation(.easeInOut(duration: SplashTransition.duration)) {
            revealingHome = true
        } completion: {
            finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onDone()
    }
}

#if canImport(UIKit)
import UIKit

/// 整行只移动一张纹理，保留亚像素位置，不在每帧重算 SwiftUI 布局。
private struct SplashWordmark: UIViewRepresentable {
    let dark: Bool
    let travelHeight: CGFloat

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: UIImage(named: dark ? "wordmark_dark" : "wordmark_light"))
        view.contentMode = .scaleAspectFit
        guard travelHeight > 0 else { return view }

        let dip = SplashTransition.dip
        let rise = SplashTransition.rise
        let motion = CAKeyframeAnimation(keyPath: "transform.translation.y")
        motion.values = [CGFloat.zero, travelHeight * dip.offset, travelHeight * rise.offset]
        motion.duration = SplashTransition.duration
        motion.keyTimes = [0, NSNumber(value: dip.duration / motion.duration), 1]
        let ease = CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1)
        motion.timingFunctions = [ease, ease]
        motion.fillMode = .forwards
        motion.isRemovedOnCompletion = false
        view.layer.add(motion, forKey: "splashTravel")
        return view
    }

    // 接受片尾容器给出的宽高，避免 UIImageView 按原图的 1200 pt 宽度撑开。
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {}
}

private final class PlayerContainerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct SplashVideoPlayerView: UIViewRepresentable {
    let url: URL
    let onEnded: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEnded: onEnded) }

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.backgroundColor = .clear
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .pause
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        context.coordinator.observe(item)
        player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerContainerView, coordinator: Coordinator) {
        uiView.playerLayer.player?.pause()
        uiView.playerLayer.player = nil
    }

    final class Coordinator {
        private let onEnded: @MainActor () -> Void
        private var observers: [NSObjectProtocol] = []

        init(onEnded: @escaping @MainActor () -> Void) { self.onEnded = onEnded }

        func observe(_ item: AVPlayerItem) {
            let callback = onEnded
            for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
                let token = NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { _ in
                    Task { @MainActor in callback() }
                }
                observers.append(token)
            }
        }

        deinit {
            for token in observers { NotificationCenter.default.removeObserver(token) }
        }
    }
}
#else
private struct SplashWordmark: View {
    let dark: Bool
    let travelHeight: CGFloat
    var body: some View {
        Image(dark ? "wordmark_dark" : "wordmark_light").resizable().scaledToFit()
    }
}

private struct SplashVideoPlayerView: View {
    let url: URL
    let onEnded: @MainActor () -> Void
    var body: some View {
        Color.clear.task { onEnded() }
    }
}
#endif
