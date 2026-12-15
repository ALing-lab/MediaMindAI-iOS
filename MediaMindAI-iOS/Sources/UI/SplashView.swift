import SwiftUI
import AVFoundation

/// 双 M 展开 2.6 秒，主页渐显 0.6 秒，字标下沉 0.1 秒再上滑淡出 0.3 秒。减弱动态效果不改变开屏。
public struct SplashView: View {
    public let onDone: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var revealing = false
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

    static let homeFadeDuration = 0.6
    static let wordmarkDipDuration = 0.1
    static let wordmarkExitDuration = 0.3
    static let wordmarkDipFraction: CGFloat = 0.0075
    static let wordmarkLiftFraction: CGFloat = wordmarkDipFraction + 0.06

    public var body: some View {
        let url = videoURL
        GeometryReader { proxy in
            let size = proxy.size
            let width = min(size.width, size.height * 1.6)
            ZStack {
                bgColor.opacity(revealing ? 0 : 1)
                    .animation(.easeInOut(duration: Self.homeFadeDuration), value: revealing)
                ZStack {
                    if let url, !revealing {
                        SplashVideoPlayerView(url: url, onEnded: revealHome)
                            .id(url)
                            .transition(.identity)
                    } else {
                        // 与 1920 × 1200 片尾的透明字标同宽、同中心，切换时不跳动。
                        Image(isDark ? "wordmark_dark" : "wordmark_light")
                            .resizable()
                            .scaledToFit()
                            .frame(width: width * 1032 / 1920)
                            .transition(.identity)
                    }
                }
                .frame(width: width, height: width / 1.6)
                // 两段位移叠加，回升时抵消下沉量，保持原来的退场终点。
                .offset(y: revealing ? size.height * Self.wordmarkDipFraction : 0)
                .animation(.easeInOut(duration: Self.wordmarkDipDuration).delay(Self.homeFadeDuration), value: revealing)
                .opacity(revealing ? 0 : 1)
                .offset(y: revealing ? -size.height * Self.wordmarkLiftFraction : 0)
                .position(x: size.width / 2, y: size.height * 0.40)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: finish)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("跳过开屏")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { finish() }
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
        guard !finished, !revealing else { return }
        let exit = Animation.easeInOut(duration: Self.wordmarkExitDuration)
            .delay(Self.homeFadeDuration + Self.wordmarkDipDuration)
        withAnimation(exit, completionCriteria: .logicallyComplete) {
            revealing = true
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
private struct SplashVideoPlayerView: View {
    let url: URL
    let onEnded: @MainActor () -> Void
    var body: some View {
        Color.clear.task { onEnded() }
    }
}
#endif
