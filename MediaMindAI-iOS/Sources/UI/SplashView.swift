import SwiftUI
import AVFoundation

/// 减弱动态效果时直接显示静态字标。两种模式都可轻点跳过。
public struct SplashView: View {
    public let onDone: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @ReduceDecorativeMotion private var reduceMotion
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
        isDark ? Color(red: 0x20 / 255.0, green: 0x20 / 255.0, blue: 0x20 / 255.0) : .white
    }

    private var videoUrl: URL? {
        let name = isDark ? "splash_dark" : "splash_light"
        return Bundle.main.url(forResource: name, withExtension: "mp4")
    }

    public var body: some View {
        let url = reduceMotion ? nil : videoUrl
        ZStack {
            bgColor.ignoresSafeArea()
            if let url {
                SplashVideoPlayerView(url: url, onEnded: finish)
                    .ignoresSafeArea()
            } else {
                Image(isDark ? "wordmark_dark" : "wordmark_light")
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 220)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: finish)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("跳过开屏")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { finish() }
        .task(id: url) {
            do { try await Task.sleep(for: url == nil ? .milliseconds(900) : .seconds(12)) }
            catch { return }
            finish()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive { finish() }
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
        context.coordinator.observe(item: item, player: player)
        player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {}

    static func dismantleUIView(_ uiView: PlayerContainerView, coordinator: Coordinator) {
        coordinator.cleanup()
        uiView.playerLayer.player = nil
    }

    final class Coordinator {
        private let onEnded: @MainActor () -> Void
        private var player: AVPlayer?
        private var observer: NSObjectProtocol?

        init(onEnded: @escaping @MainActor () -> Void) { self.onEnded = onEnded }

        func observe(item: AVPlayerItem, player: AVPlayer) {
            self.player = player
            let callback = onEnded
            observer = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    callback()
                }
            }
        }

        func cleanup() {
            player?.pause()
            player = nil
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
                observer = nil
            }
        }

        deinit { cleanup() }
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
