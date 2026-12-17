import SwiftUI
import Observation
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// MediaMind AI 视觉配色（主题橙色 #FF922E）。
public enum MMTheme {
    public static let accent = Color(red: 1.0, green: 0x92 / 255.0, blue: 0x2E / 255.0)
    public static let accentTint = accent.opacity(0.14)
    static let actionOrange = Color(red: 1.0, green: 0x88 / 255.0, blue: 0x18 / 255.0)
    public static let purpleBadge = Color(red: 0xAF / 255.0, green: 0x52 / 255.0, blue: 0xDE / 255.0)
    public static let greenOk = Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0)
    // 扫描白勾与绿底的对比度约 4.4:1，不改变其他成功状态的用色。
    static let scanCompletionGreen = Color(red: 0x24 / 255.0, green: 0x8A / 255.0, blue: 0x3D / 255.0)
    public static let redErr = Color(red: 0xFF / 255.0, green: 0x3B / 255.0, blue: 0x30 / 255.0)

    public static func providerColor(_ kind: ProviderKind) -> Color {
        switch kind {
        case .p123: return Color(red: 0x3B / 255.0, green: 0x6C / 255.0, blue: 0xF5 / 255.0)
        case .guangya: return accent
        case .webdav: return Color(red: 0x30 / 255.0, green: 0xB0 / 255.0, blue: 0xC7 / 255.0)
        }
    }

    public static func providerSymbol(_ kind: ProviderKind) -> String {
        switch kind {
        case .p123: return "cloud.fill"
        case .guangya: return "sun.max.fill"
        case .webdav: return "externaldrive.connected.to.line.below.fill"
        }
    }
}

/// 扫描和整理共享成功反馈，圆的尺寸、进行中样式与交互由入口决定。
enum ProgressCompletionMotion {
    static let fadeDuration = 0.36

    /// 先补齐外圈，再由橙转绿。
    static func outline(at progress: Double) -> (fill: CGFloat, greenOpacity: Double) {
        let phase = min(1, max(0, progress))
        let closeUntil = 0.55
        let fraction = min(1, phase / closeUntil)
        return (CGFloat(fraction * fraction * (3 - 2 * fraction)), max(0, (phase - closeUntil) / (1 - closeUntil)))
    }
}

struct ProgressCompletionRing: View {
    let opacity: Double

    var body: some View {
        Circle().stroke(MMTheme.scanCompletionGreen, lineWidth: 4).opacity(opacity)
    }
}

struct ProgressCompletionCheckmark: View {
    let diameter: CGFloat
    let complete: Bool
    let animate: Bool

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: diameter * 0.34, weight: .bold, design: .rounded))
            .foregroundStyle(MMTheme.scanCompletionGreen)
            .scaleEffect(complete ? 1 : 0.48)
            .animation(animate ? .spring(response: 0.32, dampingFraction: 0.55).delay(ProgressCompletionMotion.fadeDuration) : nil,
                       value: complete)
            .opacity(complete ? 1 : 0)
            .animation(animate ? .easeOut(duration: 0.14).delay(ProgressCompletionMotion.fadeDuration) : nil, value: complete)
    }
}

struct ProgressCompletionBurst: View {
    let diameter: CGFloat
    let complete: Bool

    var body: some View {
        ProgressCompletionRays(radius: diameter / 2, progress: complete ? 1 : 0)
            .stroke(MMTheme.scanCompletionGreen, lineWidth: max(1, diameter * 0.01))
            .padding(-20)
            .animation(.easeOut(duration: 0.32).delay(ProgressCompletionMotion.fadeDuration), value: complete)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 单次系统插值，只在完成过渡中绘制；不启动计时器。
private struct ProgressCompletionRays: Shape {
    let radius: CGFloat
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private static let directions: [CGVector] = (0..<12).map { index in
        let angle = CGFloat(index) * .pi / 6
        return CGVector(dx: cos(angle), dy: sin(angle))
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard progress > 0, progress < 1 else { return path }
        let inner = radius + 2 + radius * 0.13 * progress
        let outer = inner + radius * 0.085 * (1 - progress)
        for ray in Self.directions {
            path.move(to: CGPoint(x: rect.midX + ray.dx * inner, y: rect.midY + ray.dy * inner))
            path.addLine(to: CGPoint(x: rect.midX + ray.dx * outer, y: rect.midY + ray.dy * outer))
        }
        return path
    }
}


struct ScanProgressIcon: View {
    let size: CGFloat
    var isScanning = false

    var body: some View {
        Image(systemName: "viewfinder")
            .font(.system(size: size, weight: .medium))
            .overlay {
                Image(systemName: isScanning ? "folder.fill" : "folder")
                    .font(.system(size: size / 2, weight: .semibold))
            }
    }
}

@MainActor
enum AppHaptics {
    private static let selection = UISelectionFeedbackGenerator()
    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private static let tabImpact = UIImpactFeedbackGenerator(style: .medium)

    static func selectionChanged() {
        guard AppSettings.shared.hapticsEnabled else { return }
        selection.selectionChanged()
    }

    private static func impact(_ intensity: CGFloat) {
        guard AppSettings.shared.hapticsEnabled else { return }
        lightImpact.impactOccurred(intensity: intensity)
    }

    static func navigationRowOpened() { impact(0.55) }
    static func segmentChanged() { impact(0.70) }
    static func archiveDirectorySet() { impact(0.70) }

    static func scanCompleted() {
        guard UIApplication.shared.applicationState == .active else { return }
        impact(0.85)
    }

    static func mainTabChanged() {
        guard AppSettings.shared.hapticsEnabled else { return }
        tabImpact.impactOccurred()
    }
}

/// 只控制装饰动画。开关、滑块和交互式转场仍按各自的跟手规则处理。
@propertyWrapper
struct ReduceDecorativeMotion: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var system
    var wrappedValue: Bool { system || AppSettings.shared.reduceMotionEnabled }
}

/// 相位只由单调时钟决定。截图、切换前后台或视图重建都不会叠加循环动画。
struct ActivityRotation: ViewModifier {
    let rotating: Bool
    @ReduceDecorativeMotion private var reduceMotion
    @Environment(\.scenePhase) private var phase

    static func degrees(at time: TimeInterval) -> Double {
        (time / 1.2).truncatingRemainder(dividingBy: 1) * 360
    }

    func body(content: Content) -> some View {
        if rotating && !reduceMotion && phase == .active {
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
                content.rotationEffect(.degrees(Self.degrees(at: CACurrentMediaTime())))
                    .transaction { $0.animation = nil }
            }
        } else {
            content
        }
    }
}

func withoutViewAnimation(_ update: () -> Void) {
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction, update)
}

extension Binding where Value: Equatable {
    /// Emit only for an actual user write through this control, preserving the animation transaction.
    @MainActor
    func withSelectionFeedback(_ feedback: @escaping @MainActor () -> Void) -> Binding<Value> {
        Binding(get: { wrappedValue }, set: { value, transaction in
            guard wrappedValue != value else { return }
            self.transaction(transaction).wrappedValue = value
            feedback()
        })
    }
}

/// Native switches provide their own feedback. Use a quiet control when muted.
struct AppSwitchStyle: ToggleStyle {
    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if AppSettings.shared.hapticsEnabled {
            Toggle(configuration).toggleStyle(.switch)
        } else {
            Toggle(configuration).toggleStyle(QuietSwitchStyle())
        }
    }
}

struct QuietSwitchStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack {
                configuration.label
                Spacer(minLength: 8)
                QuietSwitchFace(isOn: configuration.isOn, reduceMotion: reduceMotion)
                    .fixedSize()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .overlay {
                        Color.clear.contentShape(Rectangle())
                            .highPriorityGesture(DragGesture(minimumDistance: 8).onEnded { drag in
                                guard abs(drag.translation.width) > abs(drag.translation.height) else { return }
                                configuration.isOn = (drag.translation.width > 0) == (direction == .leftToRight)
                            })
                    }
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(configuration).toggleStyle(.switch) }
    }
}

/// UIKit renders its own thumb and spring; only the surrounding SwiftUI button handles touch.
private struct QuietSwitchFace: UIViewRepresentable {
    var isOn: Bool
    var reduceMotion: Bool

    @MainActor
    final class Coordinator {
        var pendingValue: Bool?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UISwitch {
        let face = UISwitch()
        face.isUserInteractionEnabled = false
        face.isAccessibilityElement = false
        face.onTintColor = UIColor(MMTheme.accent)
        face.setOn(isOn, animated: false)
        return face
    }

    func updateUIView(_ face: UISwitch, context: Context) {
        let coordinator = context.coordinator
        guard !reduceMotion, face.window != nil else {
            coordinator.pendingValue = nil
            if face.isOn != isOn { face.setOn(isOn, animated: false) }
            return
        }

        // Form/List may suppress UIKit animations during a row refresh. Keep the
        // binding synchronous and let UISwitch start its own spring after that update.
        if coordinator.pendingValue != nil {
            coordinator.pendingValue = isOn
            return
        }
        guard face.isOn != isOn else { return }
        coordinator.pendingValue = isOn
        DispatchQueue.main.async { [weak face, weak coordinator] in
            guard let coordinator, let target = coordinator.pendingValue else { return }
            coordinator.pendingValue = nil
            guard let face, face.isOn != target else { return }
            face.setOn(target, animated: face.window != nil && !UIAccessibility.isReduceMotionEnabled)
        }
    }

    static func dismantleUIView(_ uiView: UISwitch, coordinator: Coordinator) {
        coordinator.pendingValue = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISwitch, context: Context) -> CGSize? {
        uiView.sizeThatFits(UIView.layoutFittingCompressedSize)
    }
}

/// Observe the original touch without a press timeout. UIKit keeps its own
/// tracking and appearance. Moving across a segment only previews its selection.
@MainActor
final class NativeSegmentPan: UIGestureRecognizer {
    private let commit: (Int) -> Void
    private var drag: SegmentDrag?
    private var nativeSelection: Int?
    private var finishing = false
    private var generation = 0
    private var control: UISegmentedControl? { view as? UISegmentedControl }
    var modelIndex = UISegmentedControl.noSegment
    var active: Bool { drag != nil }

    init(control: UISegmentedControl, commit: @escaping (Int) -> Void) {
        self.commit = commit
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        control.addGestureRecognizer(self)
    }

    func selectionChanged(to index: Int) {
        guard let control, control.isEnabled, (0..<control.numberOfSegments).contains(index) else { return }
        if active {
            nativeSelection = index
        } else {
            modelIndex = index
            commit(index)
        }
    }

    func invalidate() {
        clear()
        delegate = nil
        view?.removeGestureRecognizer(self)
    }

    func cancelInteraction() {
        guard active else { return }
        control?.cancelTracking(with: nil)
        restore()
        if state == .possible { state = .failed }
        else if state == .began || state == .changed { state = .cancelled }
    }

    private func clear() {
        generation += 1
        drag = nil
        nativeSelection = nil
        finishing = false
    }

    private func restore() {
        clear()
        guard let control else { return }
        let index = (0..<control.numberOfSegments).contains(modelIndex) ? modelIndex : UISegmentedControl.noSegment
        if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
    }

    override func reset() {
        super.reset()
        if active && !finishing { restore() }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let control, control.isEnabled, let touch = touches.first else { state = .failed; return }
        if active { restore() }
        drag = SegmentDrag(origin: modelIndex, count: control.numberOfSegments, width: control.bounds.width,
                           rightToLeft: control.effectiveUserInterfaceLayoutDirection == .rightToLeft,
                           start: touch.location(in: control), time: touch.timestamp)
        if drag == nil { state = .failed }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let control, let touch = touches.first, !finishing else { return }
        guard drag?.count == control.numberOfSegments, drag?.width == control.bounds.width,
              control.isEnabled else { cancelInteraction(); return }
        guard let index = drag?.move(to: touch.location(in: control), time: touch.timestamp) else {
            if drag?.direction == .vertical { cancelInteraction() }
            return
        }
        state = state == .possible ? .began : .changed
        guard state == .began || state == .changed else { return }
        // An earlier valueChanged may describe a segment the finger has already left.
        if nativeSelection != index { nativeSelection = nil }
        if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let control, let touch = touches.first, let drag else { state = .failed; return }
        let point = touch.location(in: control)
        let inside = control.bounds.contains(point)
        guard drag.direction == .horizontal else {
            // A tap belongs to UIKit. It can deliver valueChanged before or after this callback.
            guard inside else { cancelInteraction(); return }
            let pending = nativeSelection
            clear()
            state = .failed
            if let pending { selectionChanged(to: pending) }
            return
        }
        let target = drag.target(at: point.x, time: touch.timestamp)
        finishing = true
        let ending = generation
        state = .ended
        // Wait for UIKit's last valueChanged before updating a Form or paging its content.
        DispatchQueue.main.async { [weak self, weak control] in
            guard let self, let control, self.generation == ending else { return }
            let final = SwipeLanding.selection(origin: drag.origin, fallback: target,
                native: self.nativeSelection, count: drag.count, releasedInside: inside)
            guard control.window != nil, control.isEnabled, AppSettings.shared.hapticsEnabled,
                  control.numberOfSegments == drag.count, control.bounds.width == drag.width,
                  self.modelIndex == drag.origin else { self.restore(); return }
            self.clear()
            if control.selectedSegmentIndex != final { control.selectedSegmentIndex = final }
            if self.modelIndex != final {
                self.modelIndex = final
                self.commit(final)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        restore()
        state = state == .possible ? .failed : .cancelled
    }
}

/// Handle a committed user selection directly at the native control. Updating
/// selectedSegmentIndex to follow a page swipe does not send valueChanged.
struct NativeSegments<Value: Hashable>: UIViewRepresentable {
    let label: String
    @Binding var selection: Value
    let values: [Value]
    var preselectOnMount = false
    let title: (Value) -> String

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var picker: NativeSegments
        var lastModelIndex: Int?
        var pan: NativeSegmentPan?

        init(_ picker: NativeSegments) { self.picker = picker }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            gesture.numberOfTouches == 0
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard let control = gesture.view, let view = other.view else { return false }
            return view === control || view.isDescendant(of: control)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let control = gesture.view, let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer && control.isDescendant(of: scroll)
        }

        func selected(_ index: Int) {
            guard picker.values.indices.contains(index) else { return }
            let next = picker.values[index]
            guard next != picker.selection else { return }
            AppHaptics.segmentChanged()
            picker.selection = next
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private var modelIndex: Int { values.firstIndex(of: selection) ?? UISegmentedControl.noSegment }

    func makeUIView(context: Context) -> UISegmentedControl {
        makeControl(context.coordinator)
    }

    func makeControl(_ coordinator: Coordinator) -> UISegmentedControl {
        let control = UISegmentedControl(items: values.map(title))
        coordinator.pan = NativeSegmentPan(control: control) { [weak coordinator] index in
            coordinator?.selected(index)
        }
        coordinator.pan?.delegate = coordinator
        if preselectOnMount {
            // 从静音轨道切回时，原生控件挂载前就对齐当前选择，不补播切换。
            let index = modelIndex
            UIView.performWithoutAnimation { control.selectedSegmentIndex = index }
            coordinator.pan?.modelIndex = index
            coordinator.lastModelIndex = index
        }
        control.addAction(UIAction { [weak control] _ in
            guard let control else { return }
            coordinator.pan?.selectionChanged(to: control.selectedSegmentIndex)
        }, for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        let index = modelIndex
        let coordinator = context.coordinator
        if let pan = coordinator.pan, pan.active,
           !context.environment.isEnabled || pan.modelIndex != index || coordinator.picker.values != values {
            pan.cancelInteraction()
        }
        coordinator.picker = self
        control.accessibilityLabel = label
        if control.isEnabled != context.environment.isEnabled { control.isEnabled = context.environment.isEnabled }
        while control.numberOfSegments > values.count {
            control.removeSegment(at: control.numberOfSegments - 1, animated: false)
        }
        for (index, value) in values.enumerated() {
            let text = title(value)
            if index >= control.numberOfSegments {
                control.insertSegment(withTitle: text, at: index, animated: false)
            } else if control.titleForSegment(at: index) != text {
                control.setTitle(text, forSegmentAt: index)
            }
        }
        // A page can redraw on every drag sample. Let UIKit track the pressed
        // thumb until the bound selection actually changes.
        if coordinator.pan?.active != true && (!control.isTracking || coordinator.lastModelIndex != index) {
            if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
        }
        coordinator.lastModelIndex = index
        coordinator.pan?.modelIndex = index
    }

    static func dismantleUIView(_ control: UISegmentedControl, coordinator: Coordinator) {
        coordinator.pan?.invalidate()
        coordinator.pan = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl, context: Context) -> CGSize? {
        let naturalSize = uiView.intrinsicContentSize
        return CGSize(width: proposal.width ?? naturalSize.width, height: naturalSize.height)
    }
}

struct SettingSegments<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let values: [Value]
    let preselectOnMount: Bool
    let title: (Value) -> String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = PageMotion()
    @State private var release = MediaPageMovement()

    init(_ label: String, selection: Binding<Value>, values: [Value], preselectOnMount: Bool = false,
         title: @escaping (Value) -> String) {
        self.label = label
        _selection = selection
        self.values = values
        self.preselectOnMount = preselectOnMount
        self.title = title
    }

    var body: some View {
        if AppSettings.shared.hapticsEnabled {
            NativeSegments(label: label, selection: $selection, values: values,
                           preselectOnMount: preselectOnMount, title: title)
        } else {
            MotionSegments(pages: values, selection: $selection, motion: motion, title: title)
                .accessibilityLabel(label)
                .onReceive(motion.commands) { command in
                    switch command {
                    case .scrub(let position):
                        release.reset()
                        motion.releaseIndex = position
                    case .snap(let index):
                        if let displayed = motion.releaseIndex, values.indices.contains(index) {
                            selection = values[index]
                            release.settle(from: displayed, to: CGFloat(index), animated: !reduceMotion,
                                           onFrame: { motion.releaseIndex = $0 }) {
                                motion.releaseIndex = nil
                            }
                            return
                        }
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                            motion.index = nil
                            if values.indices.contains(index) { selection = values[index] }
                        }
                    }
                }
                .onDisappear {
                    release.reset()
                    motion.releaseIndex = nil
                    motion.fingerIndex = nil
                }
        }
    }
}

/// 同一套横滑只装在最近的纵向滚动容器上。命名和详情只接收卡内起手，任务列表排除顶部滑块。
struct TwoPagePan: UIViewRepresentable {
    enum Area: Equatable { case card, listOutsideControl, detailCard(count: Int) }
    let area: Area
    let position: () -> CGFloat
    let move: (CGFloat) -> Void
    let finish: (Int?) -> Void

    func makeUIView(context: Context) -> Marker { Marker(self) }
    func updateUIView(_ marker: Marker, context: Context) { marker.input = self }
    static func dismantleUIView(_ marker: Marker, coordinator: ()) { marker.detach() }

    final class Pan: UIPanGestureRecognizer {}

    final class Marker: UIView, UIGestureRecognizerDelegate {
        var input: TwoPagePan
        private let pan = Pan()
        private var startX: CGFloat = 0
        private var width: CGFloat = 0
        private var sign: CGFloat = 1
        private var origin: CGFloat?

        init(_ input: TwoPagePan) {
            self.input = input
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.addTarget(self, action: #selector(dragged(_:)))
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            enclosingScrollView?.addGestureRecognizer(pan)
        }

        func detach() {
            pan.view?.removeGestureRecognizer(pan)
            if origin != nil { end(nil) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let card = input.area != .listOutsideControl
            guard pan.numberOfTouches == 0, let list = pan.view, let window,
                  bounds.contains(touch.location(in: self)) == card,
                  !touch.startsInControl else { return false }
            width = card ? bounds.width : list.bounds.width
            sign = effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 : -1
            startX = touch.location(in: window).x
            if case .detailCard = input.area {
                let leadingDistance = sign < 0 ? startX - window.bounds.minX : window.bounds.maxX - startX
                guard leadingDistance > 32 else { return false }
            }
            return width > 0
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            let velocity = pan.velocity(in: window)
            if case let .detailCard(count) = input.area {
                return SwipeLanding.canPageDetail(index: Int(input.position()), count: count,
                                                  horizontal: velocity.x * sign, vertical: velocity.y)
            }
            return abs(velocity.x) > abs(velocity.y)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else { return false }
            return isDescendant(of: scroll)
        }

        private func end(_ target: Int?) {
            origin = nil
            input.finish(target)
        }

        @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { origin = input.position() }
            guard let start = origin else { return }
            guard let window else { end(nil); return }
            let travel = (gesture.location(in: window).x - startX) * sign
            switch gesture.state {
            case .began, .changed:
                if case .detailCard = input.area { return }
                input.move(min(1, max(0, start + travel / width)))
            case .ended:
                let speed = gesture.velocity(in: window).x * sign
                if case let .detailCard(count) = input.area {
                    guard input.position() == start,
                          SwipeLanding.canPageDetail(index: Int(start), count: count, horizontal: travel,
                                                     vertical: gesture.translation(in: window).y) else { end(nil); return }
                    end(Int(start) + SwipeLanding.pageStep(travel: travel, width: width, speed: speed))
                } else {
                    end(SwipeLanding.page(start: start, travel: travel, width: width, speed: speed))
                }
            case .cancelled, .failed: end(nil)
            default: break
            }
        }
    }
}

extension UIView {
    var enclosingScrollView: UIScrollView? {
        var next = superview
        while let view = next {
            if let scroll = view as? UIScrollView { return scroll }
            next = view.superview
        }
        return nil
    }
}

extension UITouch {
    /// 控件自行处理水平拖动，避免内容横滑或非边缘返回同时接管。
    var startsInControl: Bool {
        var hit = view
        while let current = hit {
            if current is UISwitch || current is UISegmentedControl || current is UISlider ||
               current is QuietTrackInput.Surface || current is UITextField || current is UITextView { return true }
            hit = current.superview
        }
        return false
    }
}

/// Both SwiftUI tracks and the frame-driven policy preview use this tap response.
enum QuietSegmentMotion {
    static let tapSpring = Spring.smooth(duration: 0.28)
    static let tapAnimation = Animation.spring(tapSpring)
}

struct QuietSegmentIndicator: View, Animatable {
    var progress: CGFloat
    let count: Int
    let rtl: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        GeometryReader { proxy in
            let cell = proxy.size.width / CGFloat(max(1, count))
            let stretch = abs(sin(.pi * progress))
            // Scale the rendered surface instead of resizing the glass effect at every touch sample.
            let width = max(1, cell - 4)
            let height = max(1, proxy.size.height - 4)
            surface
                .frame(width: width, height: height)
                .scaleEffect(x: 1 + cell * 0.18 * stretch / width, y: 1 + 5 * stretch / height)
                .position(x: PageTrackGeometry.center(for: progress, width: proxy.size.width, count: count, rightToLeft: rtl), y: proxy.size.height / 2)
        }
    }

    @ViewBuilder private var surface: some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *), !reduceTransparency {
            Capsule().fill(.clear).glassEffect(.clear, in: Capsule())
        } else {
            fallback
        }
        #else
        fallback
        #endif
    }

    private var fallback: some View {
        Capsule().fill(Color(uiColor: .secondarySystemGroupedBackground))
            .overlay { Capsule().strokeBorder(.primary.opacity(0.1), lineWidth: 0.6) }
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
    }
}

/// Fractional index of the native pager. Only the indicator observes frame-by-frame updates.
@Observable
final class PageMotion {
    var index: CGFloat?
    var fingerIndex: CGFloat?
    var pressedIndex: Int?
    let usesOuterPan: Bool
    var releaseIndex: CGFloat?
    var indicatorIndex: CGFloat? { fingerIndex ?? releaseIndex ?? index }

    let tapTiming: MediaPageMovement.Timing?

    init(usesOuterPan: Bool = false, tapTiming: MediaPageMovement.Timing? = nil) {
        self.tapTiming = tapTiming
        self.usesOuterPan = usesOuterPan
    }
    enum Command { case scrub(CGFloat), snap(Int) }
    let commands = PassthroughSubject<Command, Never>()
}

/// A held finger belongs to the segment track until it lifts. The underlying
/// SwiftUI buttons remain the accessibility elements; ordinary taps use their actions.
struct QuietTrackInput: UIViewRepresentable {
    let count: Int
    var scrollable = false
    let thumbPosition: () -> CGFloat
    let shortDragOrigin: Int
    let press: (Int?) -> Void
    let tap: (Int) -> Void
    let move: (CGFloat) -> Void
    let end: (CGFloat) -> Void
    let cancel: () -> Void

    func makeUIView(context: Context) -> Surface { Surface(self) }
    func updateUIView(_ surface: Surface, context: Context) {
        surface.input = self
        surface.isUserInteractionEnabled = context.environment.isEnabled
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var input: QuietTrackInput
        private let pan = UIPanGestureRecognizer()
        private var touchStart: CGFloat = 0
        private var holdOrigin = CGPoint.zero
        private var isScrubbingHold = false
        private var grabOffset: CGFloat = 0

        init(_ input: QuietTrackInput) {
            self.input = input
            super.init(frame: .zero)
            accessibilityElementsHidden = true
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.20
            hold.allowableMovement = 6
            addGestureRecognizer(hold)
            pan.maximumNumberOfTouches = 1
            pan.addTarget(self, action: #selector(track(_:)))
            pan.require(toFail: hold)
            addGestureRecognizer(pan)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.require(toFail: hold)
            addGestureRecognizer(tap)
            pan.delegate = self
            hold.delegate = self
        }

        required init?(coder: NSCoder) { nil }

        private func index(_ gesture: UIGestureRecognizer) -> CGFloat {
            PageTrackGeometry.index(at: gesture.location(in: self).x, width: bounds.width, count: input.count,
                                    rightToLeft: effectiveUserInterfaceLayoutDirection == .rightToLeft)
        }

        private func captureThumb(at x: CGFloat) {
            grabOffset = 0
            guard bounds.width > 0 else { return }
            let position = input.thumbPosition()
            let cellWidth = bounds.width / CGFloat(input.count)
            let logicalX = effectiveUserInterfaceLayoutDirection == .rightToLeft ? bounds.width - x : x
            let offset = position - (logicalX / cellWidth - 0.5)
            if abs(offset) <= 0.5 { grabOffset = offset }
        }

        private func dragIndex(_ gesture: UIGestureRecognizer) -> CGFloat {
            guard grabOffset != 0, bounds.width > 0 else { return index(gesture) }
            let cellWidth = bounds.width / CGFloat(input.count)
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let x = gesture.location(in: self).x + grabOffset * cellWidth * (rtl ? -1 : 1)
            return PageTrackGeometry.index(at: x, width: bounds.width, count: input.count, rightToLeft: rtl)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === pan { touchStart = touch.location(in: self).x }
            return true
        }

        private func release(_ gesture: UIGestureRecognizer) {
            let position = dragIndex(gesture)
            let origin = input.shortDragOrigin
            let vx = (gesture as? UIPanGestureRecognizer)?.velocity(in: self).x ?? 0
            let speed = effectiveUserInterfaceLayoutDirection == .rightToLeft ? -vx : vx
            let target = SwipeLanding.segment(position: position, origin: origin, count: input.count,
                                              cell: bounds.width / CGFloat(input.count), speed: speed)
            input.end(CGFloat(target))
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            input.tap(Int(index(gesture).rounded()))
        }

        private func pressedIndex(at gesture: UIGestureRecognizer) -> Int? {
            bounds.contains(gesture.location(in: self)) ? Int(index(gesture).rounded()) : nil
        }

        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            let point = gesture.location(in: self)
            switch gesture.state {
            case .began:
                captureThumb(at: point.x)
                holdOrigin = point
                isScrubbingHold = false
                input.press(pressedIndex(at: gesture))
            case .changed:
                let dx = abs(point.x - holdOrigin.x)
                let dy = abs(point.y - holdOrigin.y)
                if !isScrubbingHold && dx >= 6 && dx > dy {
                    isScrubbingHold = true
                    input.press(nil)
                }
                if isScrubbingHold {
                    input.move(dragIndex(gesture))
                } else {
                    input.press(pressedIndex(at: gesture))
                }
            case .ended:
                input.press(nil)
                if isScrubbingHold {
                    release(gesture)
                } else if let target = pressedIndex(at: gesture) {
                    input.tap(target)
                }
                isScrubbingHold = false
            case .cancelled:
                input.press(nil)
                if isScrubbingHold { input.cancel() }
                isScrubbingHold = false
            default: break
            }
        }

        @objc private func track(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                captureThumb(at: touchStart)
                input.move(dragIndex(gesture))
            case .changed: input.move(dragIndex(gesture))
            case .ended: release(gesture)
            case .cancelled: input.cancel()
            default: break
            }
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard gesture === pan else { return true }
            let velocity = pan.velocity(in: self)
            guard abs(velocity.x) > abs(velocity.y) else { return false }
            // On long season strips leave the unselected labels free for scrolling.
            return !input.scrollable || PageTrackGeometry.hitsThumb(
                at: touchStart, position: input.thumbPosition(), width: bounds.width, count: input.count,
                rightToLeft: effectiveUserInterfaceLayoutDirection == .rightToLeft)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer else { return false }
            return isDescendant(of: scroll)
        }
    }
}

/// Dragging the control drives the same scroll view as dragging the page.
struct PageTrackDrag: ViewModifier {
    let motion: PageMotion
    let count: Int
    let selectedIndex: Int
    var scrollable = false
    let tap: (Int) -> Void

    func body(content: Content) -> some View {
        if count > 1 {
            content.overlay {
                QuietTrackInput(count: count, scrollable: scrollable,
                                thumbPosition: { motion.indicatorIndex ?? CGFloat(selectedIndex) },
                                shortDragOrigin: selectedIndex,
                                press: { motion.pressedIndex = $0 },
                                tap: tap, move: scrub, end: finish,
                                cancel: { finish(at: CGFloat(selectedIndex)) })
                    .accessibilityHidden(true)
            }
            .onDisappear {
                motion.pressedIndex = nil
                motion.fingerIndex = nil
            }
        } else {
            content
        }
    }

    private func scrub(_ index: CGFloat) {
        guard motion.fingerIndex != index else { return }
        withoutViewAnimation {
            motion.fingerIndex = index
            motion.commands.send(.scrub(index))
        }
    }

    private func finish(at index: CGFloat) {
        guard motion.fingerIndex != nil else { return }
        motion.fingerIndex = nil
        motion.commands.send(.snap(Int(index.rounded())))
    }
}

struct MotionSegments<Page: Hashable>: View {
    let pages: [Page]
    @Binding var selection: Page
    let motion: PageMotion
    var tint: Color? = nil
    let nativeLabel: String?
    let scrollableTrack: Bool
    let title: (Page) -> String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction

    init(pages: [Page], selection: Binding<Page>, motion: PageMotion, nativeLabel: String? = nil, tint: Color? = nil, scrollableTrack: Bool = false,
         title: @escaping (Page) -> String) {
        self.pages = pages
        self._selection = selection
        self.motion = motion
        self.nativeLabel = nativeLabel
        self.tint = tint
        self.scrollableTrack = scrollableTrack
        self.title = title
    }

    var body: some View {
        if let nativeLabel, AppSettings.shared.hapticsEnabled {
            NativeSegments(label: nativeLabel, selection: $selection, values: pages, title: title)
        } else {
            track
        }
    }

    private var indicatorPosition: CGFloat {
        motion.indicatorIndex ?? CGFloat(pages.firstIndex(of: selection) ?? 0)
    }

    private var track: some View {
        HStack(spacing: 0) {
            ForEach(Array(pages.enumerated()), id: \.element) { index, page in
                Button {
                    select(page)
                } label: {
                    Text(title(page))
                        .modifier(SegmentLabelWeight(position: indicatorPosition, index: index,
                                                     pressedIndex: motion.pressedIndex, highlightsTintedTitle: tint != nil))
                        .font(.subheadline.weight(selection == page ? .semibold : .regular))
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(tint != nil && selection == page ? Color.white : Color.primary)
                .id(page)
                .accessibilityAddTraits(page == selection ? .isSelected : [])
            }
        }
        .background {
            GeometryReader { geo in
                let count = CGFloat(max(1, pages.count))
                let width = geo.size.width / count
                let index = indicatorPosition
                if let tint {
                    Capsule().fill(tint)
                        .frame(width: max(0, width - 4), height: max(0, geo.size.height - 4))
                        .position(x: PageTrackGeometry.center(for: index, width: geo.size.width, count: pages.count,
                                                              rightToLeft: direction == .rightToLeft), y: geo.size.height / 2)
                } else {
                    QuietSegmentIndicator(progress: index, count: pages.count, rtl: direction == .rightToLeft)
                }
            }
        }
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        .modifier(PageTrackDrag(motion: motion, count: pages.count, selectedIndex: pages.firstIndex(of: selection) ?? 0,
                                scrollable: scrollableTrack) { index in
            if pages.indices.contains(index) { select(pages[index]) }
        })
    }

    private func select(_ page: Page) {
        if motion.releaseIndex != nil, let target = pages.firstIndex(of: page) {
            motion.commands.send(.snap(target))
            return
        }
        guard selection != page else { return }
        AppHaptics.segmentChanged()
        withAnimation(reduceMotion ? nil : QuietSegmentMotion.tapAnimation) { selection = page }
    }
}

/// 无滑块的页签统一按轻点切换，重复点击不产生反馈。
struct DiscreteTabButton<Value: Equatable, Label: View>: View {
    let value: Value
    @Binding var selection: Value
    @ViewBuilder let label: () -> Label
    @ReduceDecorativeMotion private var reduceMotion

    var body: some View {
        Button {
            guard selection != value else { return }
            AppHaptics.segmentChanged()
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { selection = value }
        } label: { label() }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == value ? .isSelected : [])
    }
}

/// Underlines and individual tab buttons have a discrete selection rather than a moving thumb.
struct DiscreteSegmentTitle: ViewModifier {
    let selected: Bool
    var style: Font = .subheadline

    func body(content: Content) -> some View {
        if AppSettings.shared.hapticsEnabled {
            content
        } else {
            content
                .font(style.weight(selected ? .semibold : .regular))
                .transaction { $0.animation = nil }
        }
    }
}

/// Resolve the weight from the same interpolated position as the thumb, including during taps.
struct SegmentLabelWeight: AnimatableModifier {
    var position: CGFloat
    let index: Int
    let pressedIndex: Int?

    let highlightsTintedTitle: Bool
    let pointSize: CGFloat?
    @ScaledMetric(relativeTo: .subheadline) private var defaultSize: CGFloat = 15
    @Environment(\.legibilityWeight) private var legibilityWeight

    init(position: CGFloat, index: Int, pressedIndex: Int?, pointSize: CGFloat? = nil, highlightsTintedTitle: Bool = false) {
        self.position = position
        self.index = index
        self.pressedIndex = pressedIndex
        self.highlightsTintedTitle = highlightsTintedTitle
        self.pointSize = pointSize
    }

    var animatableData: CGFloat {
        get { position }
        set { position = newValue }
    }

    func body(content: Content) -> some View {
        if AppSettings.shared.hapticsEnabled {
            content
        } else {
            let coverage = max(0, 1 - abs(position - CGFloat(index)))
            let normal: UIFont.Weight = legibilityWeight == .bold ? .medium : .regular
            let selected: UIFont.Weight = legibilityWeight == .bold ? .bold : .semibold
            let weight = UIFont.Weight(rawValue: normal.rawValue + coverage * (selected.rawValue - normal.rawValue))
            let font = UIFont.systemFont(ofSize: pointSize ?? defaultSize, weight: weight)
            let label = content.font(Font(font))
                .opacity(pressedIndex == index ? 0.45 : 1)
                .transaction { $0.animation = nil }
            if highlightsTintedTitle {
                label.foregroundStyle(Int(position.rounded()) == index ? Color.white : Color.primary)
            } else {
                label
            }
        }
    }
}

/// Scrubbing has a known fractional offset. Move the existing scroll view directly
/// so a touch sample does not need to resolve and scroll to a SwiftUI view ID.
@MainActor
private final class PageScrubDriver {
    weak var scroll: UIScrollView?
    lazy var release = MediaPageMovement()

    var displayedFraction: CGFloat? {
        guard let scroll else { return nil }
        let insets = scroll.adjustedContentInset
        let travel = scroll.contentSize.width + insets.left + insets.right - scroll.bounds.width
        guard travel > 0 else { return nil }
        return min(1, max(0, (scroll.contentOffset.x + insets.left) / travel))
    }

    func move(to fraction: CGFloat) -> Bool {
        guard let scroll else { return false }
        let insets = scroll.adjustedContentInset
        let travel = scroll.contentSize.width + insets.left + insets.right - scroll.bounds.width
        guard travel > 0 else { return false }
        let x = -insets.left + travel * min(1, max(0, fraction))
        if scroll.contentOffset.x != x {
            scroll.setContentOffset(CGPoint(x: x, y: scroll.contentOffset.y), animated: false)
        }
        return true
    }
}

private struct PageScrollMarker: UIViewRepresentable {
    let driver: PageScrubDriver
    let usesOuterPan: Bool

    final class Marker: UIView {
        weak var driver: PageScrubDriver?
        var usesOuterPan = false
        private weak var disabledPan: UIPanGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            restorePan()
            guard window != nil else { return }
            guard let scroll = enclosingScrollView else { return }
            driver?.scroll = scroll
            if usesOuterPan, scroll.panGestureRecognizer.isEnabled {
                disabledPan = scroll.panGestureRecognizer
                scroll.panGestureRecognizer.isEnabled = false
            }
        }

        func restorePan() {
            disabledPan?.isEnabled = true
            disabledPan = nil
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.driver = driver
        marker.usesOuterPan = usesOuterPan
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {}
    static func dismantleUIView(_ marker: Marker, coordinator: ()) { marker.restorePan() }
}

/// An inline horizontal pager whose selected page determines the enclosing vertical scroll range.
struct InlineSegmentedPager<Page: Hashable, Content: View>: View {
    let pages: [Page]
    @Binding var selection: Page
    let initialHeight: CGFloat
    let motion: PageMotion
    let shortPageViewport: CGFloat?
    var fixedHeight: CGFloat? = nil
    @Environment(\.layoutDirection) private var direction
    var didSettle: ((Page) -> Void)? = nil
    var didMeasure: ((Page, CGFloat) -> Void)? = nil
    @ViewBuilder let content: (Page) -> Content
    @State private var heights: [Page: CGFloat] = [:]
    @Namespace private var viewport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollPage: Page?
    @State private var settledPage: Page?
    @State private var requestedPage: Page?

    @State private var scrubbing = false
    @State private var scrollDriver = PageScrubDriver()
    @Namespace private var fullTrack
    @State private var alignedPage: Page?

    init(pages: [Page], selection: Binding<Page>, initialHeight: CGFloat, motion: PageMotion,
         fixedHeight: CGFloat? = nil, shortPageViewport: CGFloat? = nil, didSettle: ((Page) -> Void)? = nil,
         didMeasure: ((Page, CGFloat) -> Void)? = nil, @ViewBuilder content: @escaping (Page) -> Content) {
        self.pages = pages
        self._selection = selection
        self.initialHeight = initialHeight
        self.motion = motion
        self.shortPageViewport = shortPageViewport
        self.fixedHeight = fixedHeight
        self.didSettle = didSettle
        self.didMeasure = didMeasure
        self.content = content
    }

    private func settle(_ page: Page) {
        guard !scrubbing, settledPage != nil || selection == page || requestedPage == page,
              requestedPage == nil || requestedPage == page else { return }
        requestedPage = nil
        if selection != page {
            AppHaptics.segmentChanged()
            selection = page
        }
        guard settledPage != page else { return }
        settledPage = page
        didSettle?(page)
    }

    private func physicalFraction(_ index: CGFloat) -> CGFloat {
        let fraction = index / CGFloat(max(1, pages.count - 1))
        return direction == .rightToLeft ? 1 - fraction : fraction
    }

    private func moveDuringDrag(_ index: CGFloat) {
        motion.releaseIndex = index
        _ = scrollDriver.move(to: physicalFraction(index))
    }

    private var displayedIndex: CGFloat? {
        guard let fraction = scrollDriver.displayedFraction else { return nil }
        return (direction == .rightToLeft ? 1 - fraction : fraction) * CGFloat(pages.count - 1)
    }

    private func animatePage(to index: Int, from displayed: CGFloat, timing: MediaPageMovement.Timing) {
        let page = pages[index]
        let end = CGFloat(index)
        scrubbing = true
        requestedPage = page
        motion.releaseIndex = displayed
        scrollDriver.release.settle(from: displayed, to: end, animated: !reduceMotion,
                                    timing: timing, onFrame: moveDuringDrag) {
            moveDuringDrag(end)
            motion.index = end
            motion.releaseIndex = nil
            scrubbing = false
            scrollPage = page
            settle(page)
        }
    }

    private func endInteractiveMove() {
        guard scrubbing || motion.releaseIndex != nil else { return }
        scrollDriver.release.reset()
        motion.releaseIndex = nil
        scrubbing = false
        requestedPage = nil
    }

    private var pagerHeight: CGFloat {
        if let fixedHeight { return fixedHeight }
        let current = heights[settledPage ?? selection] ?? initialHeight
        return max(current, shortPageViewport ?? 0)
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(pages, id: \.self) { page in
                        content(page)
                            .containerRelativeFrame(.horizontal)
                            .frame(height: fixedHeight)
                            .fixedSize(horizontal: false, vertical: fixedHeight == nil)
                            .onGeometryChange(for: CGFloat?.self) { proxy in
                                guard page == pages.first, proxy.size.width > 0 else { return nil }
                                let rect = proxy.frame(in: .named(viewport))
                                let offset = direction == .rightToLeft ? rect.maxX - rect.width : -rect.minX
                                return min(CGFloat(pages.count - 1), max(0, offset / rect.width))
                            } action: { index in
                                guard let index, motion.releaseIndex == nil else { return }
                                motion.index = displayedIndex ?? index
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                guard height > 0, heights[page] != height else { return }
                                heights[page] = height
                                didMeasure?(page, height)
                            }
                            .onGeometryChange(for: Bool.self) { proxy in
                                abs(proxy.frame(in: .named(viewport)).minX) < 0.5 && proxy.size.width > 0
                            } action: { aligned in
                                if aligned {
                                    alignedPage = page
                                    if scrollPage == page { settle(page) }
                                } else if alignedPage == page { alignedPage = nil }
                            }
                            // Measure the intrinsic page first, then give both scroll targets the same top and height.
                            .frame(height: shortPageViewport == nil ? nil : pagerHeight, alignment: .top)
                            .accessibilityHidden(selection != page)
                            .id(page)
                    }
                }
                .scrollTargetLayout()
                .background {
                    PageScrollMarker(driver: scrollDriver, usesOuterPan: motion.usesOuterPan)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .id(fullTrack)
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .coordinateSpace(name: viewport)
            .scrollPosition(id: $scrollPage, anchor: shortPageViewport == nil ? .leading : .topLeading)
            .onChange(of: scrollPage) { _, page in
                if let page, alignedPage == page { settle(page) }
            }
            .onChange(of: selection, initial: true) { _, page in
                // A second tap may reverse before scrollPosition changes its nearest page.
                let interrupted = scrubbing
                endInteractiveMove()
                if !interrupted, scrollPage == page, requestedPage == nil || requestedPage == page { return }
                if let timing = motion.tapTiming, !reduceMotion, scrollPage != nil || interrupted,
                   let displayed = displayedIndex, let index = pages.firstIndex(of: page) {
                    animatePage(to: index, from: displayed, timing: timing)
                    return
                }
                requestedPage = page
                withAnimation(scrollPage == nil || reduceMotion ? nil : .smooth(duration: 0.28)) {
                    if scrollPage == page {
                        reader.scrollTo(page, anchor: shortPageViewport == nil ? .leading : .topLeading)
                    } else {
                        scrollPage = page
                    }
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { drag in
                if abs(drag.translation.width) > abs(drag.translation.height) {
                    endInteractiveMove()
                    requestedPage = nil
                }
            }, including: motion.usesOuterPan ? .subviews : .all)
            .frame(height: pagerHeight, alignment: .top)
            .onDisappear { endInteractiveMove() }
            .onReceive(motion.commands) { command in
                switch command {
                case let .scrub(index):
                    guard pages.count > 1 else { endInteractiveMove(); return }
                    if requestedPage != nil { scrollDriver.release.reset() }
                    else if scrubbing, motion.releaseIndex == index { return }
                    scrubbing = true
                    requestedPage = nil
                    let fraction = physicalFraction(index)
                    if scrollDriver.move(to: fraction) {
                        motion.releaseIndex = index
                    } else {
                        motion.releaseIndex = nil
                        reader.scrollTo(fullTrack, anchor: UnitPoint(x: fraction, y: 0))
                    }
                case let .snap(index):
                    guard pages.indices.contains(index) else { endInteractiveMove(); return }
                    let page = pages[index]
                    if let displayed = motion.releaseIndex {
                        if requestedPage != page { animatePage(to: index, from: displayed, timing: .snap) }
                        return
                    }
                    scrubbing = false
                    requestedPage = page
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                        reader.scrollTo(page, anchor: shortPageViewport == nil ? .leading : .topLeading)
                    }
                    if alignedPage == page { settle(page) }
                }
            }
        }
    }
}

public struct ProviderBadgeIcon: View {
    public let kind: ProviderKind
    public var size: CGFloat = 36
    public init(kind: ProviderKind, size: CGFloat = 36) {
        self.kind = kind
        self.size = size
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(MMTheme.providerColor(kind))
            Image(systemName: MMTheme.providerSymbol(kind))
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

/// TMDB 代理海报缩略图组件（1:1 对标 Android `TmdbImage.kt`）：
/// 走 `TmdbImageLoader`（代理 + 镜像回退 + 防劫持）；无图显示占位图标；失败显示点击重试图标。
public struct TmdbImageView: View {
    public let url: URL?
    public var placeholderSystemName: String
    public var allowRetry: Bool
    public var hidePlaceholderOnFailure: Bool
    public var fadeOnLoad: Bool
    @ReduceDecorativeMotion private var reduceMotion

    #if canImport(UIKit)
    @State private var decodedImage: UIImage? = nil
    #endif
    @State private var failed = false
    @State private var attempt = 0
    @State private var loadedUrl: String? = nil

    public init(
        url: URL?,
        placeholderSystemName: String = "film",
        allowRetry: Bool = true,
        hidePlaceholderOnFailure: Bool = false,
        fadeOnLoad: Bool = false
    ) {
        self.url = url
        self.placeholderSystemName = placeholderSystemName
        self.allowRetry = allowRetry
        self.hidePlaceholderOnFailure = hidePlaceholderOnFailure
        self.fadeOnLoad = fadeOnLoad
    }

    public var body: some View {
        ZStack {
            if url != nil {
                #if canImport(UIKit)
                if let uiImg = decodedImage {
                    Color.clear
                        .overlay(
                            Image(uiImage: uiImg)
                                .resizable()
                                .scaledToFill()
                        )
                        .clipped()
                } else if failed {
                    if allowRetry {
                        Button {
                            failed = false
                            attempt += 1
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("重试加载海报")
                    } else if hidePlaceholderOnFailure {
                        Color.clear
                    } else {
                        Image(systemName: placeholderSystemName)
                            .foregroundStyle(.secondary)
                    }
                } else if !hidePlaceholderOnFailure {
                    ProgressView()
                        .controlSize(.small)
                }
                #else
                Image(systemName: placeholderSystemName)
                    .foregroundStyle(.secondary)
                #endif
            } else if !hidePlaceholderOnFailure {
                Image(systemName: placeholderSystemName)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: url?.absoluteString) { _, newVal in
            if newVal != loadedUrl {
                #if canImport(UIKit)
                decodedImage = nil
                #endif
                loadedUrl = nil
                failed = false
                attempt = 0
            }
        }
        .task(id: "\(url?.absoluteString ?? "")#\(attempt)") {
            guard let url else {
                #if canImport(UIKit)
                decodedImage = nil
                #endif
                loadedUrl = nil
                failed = false
                return
            }
            let targetUrl = url.absoluteString
            if loadedUrl != targetUrl {
                #if canImport(UIKit)
                decodedImage = nil
                #endif
            }
            failed = false
            let data = await TmdbImageLoader.shared.load(urlString: targetUrl, bypassCache: attempt > 0)
            guard !Task.isCancelled else { return }
            #if canImport(UIKit)
            if let data, let img = UIImage(data: data) {
                if fadeOnLoad && !reduceMotion {
                    withAnimation(.easeOut(duration: 0.18)) { decodedImage = img }
                } else {
                    decodedImage = img
                }
                loadedUrl = targetUrl
                failed = false
            } else {
                decodedImage = nil
                failed = true
            }
            #else
            failed = (data == nil)
            #endif
        }
    }
}

extension MMTheme {
    public static func opLabel(_ op: String) -> String {
        switch op {
        case "rename": return "重命名"
        case "mkdir": return "新建目录"
        case "move": return "移动"
        case "artwork": return "刮削"
        case "delete", "trash": return "清理"
        case "skip": return "跳过"
        case "unmatched": return "待匹配"
        case "upload": return "上传"
        case "backup": return "备份"
        case "quarantine": return "暂存"
        case "retention_move": return "保留区"
        case "undo_stash": return "撤销暂存"
        default: return op
        }
    }
}

extension View {
    /// 让标题栏下方的滚动内容通过系统模糊渐隐。
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// 统一顶部柔和品牌光晕（用于云盘 / 预览 / 任务 / 设置四大主页面）。
public struct TopAmbientGlow: View {
    private let height: CGFloat
    public init(height: CGFloat = 180) { self.height = height }

    public var body: some View {
        LinearGradient(
            colors: [
                MMTheme.accent.opacity(0.22),
                MMTheme.accent.opacity(0.06),
                Color.clear
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .ignoresSafeArea(edges: [.top, .horizontal])
        .allowsHitTesting(false)
    }
}

/// 即时筛选共用输入、清空和收起键盘的行为，容器负责位置和取消。
struct AppSearchField: View {
    let prompt: String
    @Binding var text: String
    let focus: FocusState<Bool>.Binding
    var submitted: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $text)
                .focused(focus)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    focus.wrappedValue = false
                    submitted?()
                }
            if !text.isEmpty {
                Button {
                    text = ""
                    focus.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
    }
}

/// 按需展开搜索条：默认收起不占版面、推入过渡零重影；点右上角放大镜后平滑展开并自动聚焦。
public struct CollapsibleSearchBar: View {
    @Binding public var text: String
    @Binding public var isPresented: Bool
    public let prompt: String
    @FocusState private var focused: Bool
    @ReduceDecorativeMotion private var reduceMotion

    public init(text: Binding<String>, isPresented: Binding<Bool>, prompt: String) {
        self._text = text
        self._isPresented = isPresented
        self.prompt = prompt
    }

    public var body: some View {
        if isPresented {
            HStack(spacing: 8) {
                AppSearchField(prompt: prompt, text: $text, focus: $focused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button("取消") {
                    focused = false
                    text = ""
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        isPresented = false
                    }
                }
                .font(.subheadline)
                .foregroundStyle(MMTheme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 6)
            .clipped()
            .transition(.move(edge: .top).combined(with: .opacity))
            .task {
                if !reduceMotion { try? await Task.sleep(for: .milliseconds(220)) }
                guard !Task.isCancelled, isPresented else { return }
                focused = true
            }
            .onDisappear {
                focused = false
            }
        }
    }
}

/// 底部悬浮圆形放大镜搜索组件（贴合 iOS 26/27 Liquid Glass 视觉，默认收起为右下角独立圆标，点击后在底部平滑展开搜索胶囊）。
public struct BottomFloatingSearchModifier: ViewModifier {
    @Binding var text: String
    let prompt: String
    let bottomOffset: CGFloat
    let visible: Bool

    @State private var isExpanded = false
    @FocusState private var focused: Bool
    @ReduceDecorativeMotion private var reduceMotion

    public func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                if visible {
                    if isExpanded {
                        HStack(spacing: 8) {
                            AppSearchField(prompt: prompt, text: $text, focus: $focused)
                                .font(.subheadline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
                            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)

                            Button {
                                focused = false
                                text = ""
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                    isExpanded = false
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(.label))
                                    .frame(width: 42, height: 42)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
                                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消搜索")
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, bottomOffset)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .task {
                            if !reduceMotion { try? await Task.sleep(for: .milliseconds(220)) }
                            guard !Task.isCancelled, isExpanded else { return }
                            focused = true
                        }
                        .onDisappear {
                            focused = false
                        }
                    } else {
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                isExpanded = true
                            }
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 19, weight: .semibold))
                                    .foregroundStyle(text.isEmpty ? Color(.label) : MMTheme.accent)
                                    .frame(width: 48, height: 48)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(
                                        Circle().strokeBorder(
                                            text.isEmpty ? Color.primary.opacity(0.12) : MMTheme.accent.opacity(0.45),
                                            lineWidth: 0.8
                                        )
                                    )
                                    .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                                if !text.isEmpty {
                                    Circle()
                                        .fill(MMTheme.accent)
                                        .frame(width: 9, height: 9)
                                        .offset(x: -4, y: 4)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("搜索")
                        .padding(.trailing, 18)
                        .padding(.bottom, bottomOffset)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                    }
                }
            }
            .onChange(of: visible) { _, nowVisible in
                if !nowVisible {
                    focused = false
                    isExpanded = false
                }
            }
    }
}

public extension View {
    func bottomFloatingSearch(
        text: Binding<String>,
        prompt: String,
        bottomOffset: CGFloat = 16,
        visible: Bool = true
    ) -> some View {
        modifier(BottomFloatingSearchModifier(text: text, prompt: prompt, bottomOffset: bottomOffset, visible: visible))
    }
}


extension View {
    func removalSwipe(_ title: String = "删除", enabled: Bool = true, action: @escaping () -> Void) -> some View {
        swipeActions(allowsFullSwipe: AppSettings.shared.hapticsEnabled) {
            if enabled { Button(title, role: .destructive, action: action) }
        }
    }

    /// 仅用于随页面结束的查询、校验等短请求，后台任务独立运行。
    func viewRequest(_ busy: Binding<Bool>, perform: @escaping @MainActor () async -> Void) -> some View {
        let requested = busy.wrappedValue
        return task(id: requested) { @MainActor in
            guard requested, !Task.isCancelled else { return }
            await perform()
            if !Task.isCancelled { busy.wrappedValue = false }
        }
        .onDisappear { if busy.wrappedValue { busy.wrappedValue = false } }
    }
}

// 普通按钮允许拖出后回到热区松手。这里仅在系统识别为轻点时触发，
// 不另加零距离拖动，以免抢走 List 的滚动或导航栈的返回手势。
struct TapOnlyStyle: PrimitiveButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .onTapGesture { if isEnabled { configuration.trigger() } }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if isEnabled { configuration.trigger() } }
    }
}

/// 圆圈保持原来的大小和配色，复用目录勾选的填充和勾形动画。
struct SelectionCircleMark: View {
    let selected: Bool
    var showsOutline = true
    @Environment(\.colorScheme) private var colorScheme
    @ReduceDecorativeMotion private var reduceMotion

    var body: some View {
        Image(systemName: "circle")
            .foregroundStyle(showsOutline ? Color.secondary : .clear)
            .accessibilityRepresentation {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(!selected && !showsOutline)
            }
            .overlay {
                Image(systemName: "circle.fill")
                    .foregroundStyle(MMTheme.accent)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .overlay {
                Image(systemName: "checkmark").fontWeight(.bold).scaleEffect(0.65)
                    .foregroundStyle(colorScheme == .dark ? Color.black : .white)
                    .scaleEffect(selected || reduceMotion ? 1 : 0.62)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: selected)
            .transaction {
                if reduceMotion {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
            }
    }

}

/// 预览和失败重试共用轻点判定，选择范围由各自的业务规则决定。
struct SelectionButton: View {
    let selected: Bool
    let name: String
    var square = false
    let action: () -> Void

    var body: some View {
        Button {
            AppHaptics.selectionChanged()
            action()
        } label: {
            Group {
                if square {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .foregroundStyle(selected ? MMTheme.accent : .secondary)
                } else {
                    SelectionCircleMark(selected: selected)
                }
            }
            .font(.title3)
            .frame(width: 44, height: 44)
        }
        .buttonStyle(TapOnlyStyle())
        .accessibilityLabel((selected ? "取消勾选 " : "勾选 ") + name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 普通与减弱模式共用系统确认框。只有确认键会调用操作。
struct ConfirmedButton: View {
    let title: String
    let question: String
    let message: String
    let action: () -> Void
    @State private var confirming = false
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, question: String? = nil, message: String, action: @escaping () -> Void) {
        self.title = title
        self.question = question ?? title + "？"
        self.message = message
        self.action = action
    }

    var body: some View {
        Button(title, role: .destructive) { confirming = true }
            .alert(question, isPresented: $confirming) {
                Button(title, role: .destructive) { if enabled { action() } }
                Button("取消", role: .cancel) {}
            } message: { Text(message) }
    }
}

/// 筛选只更新当前页面。需要另开弹窗的操作仍在弹层退出后执行。
enum QuietMenuSelection {
    case immediate
    case afterDismissal
    case afterInstantDismissal

    @MainActor
    func choose(_ action: @escaping () -> Void, open isOpen: Binding<Bool>, pending: Binding<(() -> Void)?>) {
        guard isOpen.wrappedValue, pending.wrappedValue == nil else { return }
        switch self {
        case .immediate:
            withoutViewAnimation {
                action()
                isOpen.wrappedValue = false
            }
        case .afterDismissal:
            pending.wrappedValue = action
            isOpen.wrappedValue = false
        case .afterInstantDismissal:
            pending.wrappedValue = action
            withoutViewAnimation { isOpen.wrappedValue = false }
        }
    }
}

/// Use the platform's slide-to-select menu when feedback is enabled.
struct AppActionMenu<Actions: View, Title: View>: View {
    var quietSelection: QuietMenuSelection = .afterDismissal
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let label: () -> Title
    @State private var open = false

    var body: some View {
        if AppSettings.shared.hapticsEnabled {
            Menu(content: actions, label: label)
        } else {
            Button { open = true } label: { label() }
                .buttonStyle(.plain)
                .modifier(QuietMenuPresentation(open: $open, selection: quietSelection, actions: actions))
        }
    }
}

struct QuietMenuPresentation<Actions: View>: ViewModifier {
    @Binding var open: Bool
    var presentsBelow = false
    var selection: QuietMenuSelection = .afterDismissal
    @ViewBuilder let actions: () -> Actions
    @State private var pending: (() -> Void)?

    func body(content: Content) -> some View {
        if presentsBelow {
            content.popover(isPresented: $open, attachmentAnchor: .point(.bottom), arrowEdge: .top) { menu }
        } else {
            content.popover(isPresented: $open, attachmentAnchor: .point(.trailing)) { menu }
        }
    }

    private var menu: some View {
        ViewThatFits(in: .vertical) {
            menuItems
            ScrollView { menuItems }
        }
        .frame(idealWidth: 260)
        .presentationCompactAdaptation(.popover)
        .onDisappear {
            let action = pending
            pending = nil
            action?()
        }
    }

    private var menuItems: some View {
        VStack(alignment: .leading, spacing: 0) { actions() }
            .padding(8)
            .buttonStyle(QuietMenuItemStyle { action in
                selection.choose(action, open: $open, pending: $pending)
            })
    }
}

private struct QuietMenuItemStyle: PrimitiveButtonStyle {
    let choose: (@escaping () -> Void) -> Void
    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) { choose { configuration.trigger() } } label: {
            configuration.label
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct QuietCopyAction: ViewModifier {
    let text: String
    @State private var open = false

    private func copy() { UIPasteboard.general.string = text }

    func body(content: Content) -> some View {
        content.simultaneousGesture(LongPressGesture().onEnded { _ in open = true })
            .modifier(QuietMenuPresentation(open: $open) { Button("复制", action: copy) })
            .accessibilityAction(named: Text("复制")) { copy() }
    }
}

/// 从行尾的当前值与箭头打开菜单。
public struct OptionSheetPickerRow<Value: Hashable>: View {
    @State private var quietOptionsOpen = false
    public let title: String
    @Binding public var selection: Value
    public let options: [(value: Value, label: String)]

    public init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)]) {
        self.title = title
        self._selection = selection
        self.options = options
    }

    public var body: some View {
        let currentLabel = options.first { $0.value == selection }?.label ?? ""
        HStack {
            Text(title)
                .foregroundStyle(.primary)
                .accessibilityHidden(true)
            Spacer(minLength: 12)
            if AppSettings.shared.hapticsEnabled {
                NativeOptionMenu(title: title, currentLabel: currentLabel) {
                    options.map { option in
                        UIAction(title: option.label, state: option.value == selection ? .on : .off) { _ in
                            select(option.value)
                        }
                    }
                }
            } else {
                Button { quietOptionsOpen = true } label: {
                    HStack(spacing: 4) {
                        Text(currentLabel).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(MMTheme.accent)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(currentLabel)
                .popover(isPresented: $quietOptionsOpen, attachmentAnchor: .point(.trailing)) {
                    PopoverOptions(title: title, options: options, selected: selection) { value in
                        select(value)
                        quietOptionsOpen = false
                    }
                    .presentationCompactAdaptation(.popover)
                }
            }
        }
        .padding(.horizontal, 20)
        .disabled(options.isEmpty)
        .listRowInsets(EdgeInsets())
    }

    private func select(_ value: Value) {
        guard selection != value else { return }
        withoutViewAnimation { selection = value }
    }
}

/// Short lists support sliding inside the open menu. Long lists keep native scrolling.
struct PopoverOptions<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    let selected: Value
    var selectedTitleColor: Color? = nil
    var rowVerticalPadding: CGFloat = 0
    let choose: (Value) -> Void
    @Namespace private var list
    @State private var frames: [Value: CGRect] = [:]
    @GestureState private var highlighted: Value?

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.footnote).foregroundStyle(.secondary).padding(8)
            ViewThatFits(in: .vertical) {
                rows(measure: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .highPriorityGesture(DragGesture(minimumDistance: 5, coordinateSpace: .named(list))
                        .updating($highlighted) { drag, value, _ in value = option(at: drag.location) }
                        .onEnded { drag in
                            if let value = option(at: drag.location) { choose(value) }
                        })
                    .coordinateSpace(name: list)
                ScrollView { rows(measure: false) }
            }
        }
        .padding(8)
        .frame(idealWidth: 260)
    }

    private func option(at point: CGPoint) -> Value? {
        options.first { frames[$0.value]?.contains(point) == true }?.value
    }

    private func rows(measure: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                Button { choose(option.value) } label: {
                    HStack {
                        if let selectedTitleColor {
                            Text(option.label)
                                .foregroundStyle(selected == option.value ? selectedTitleColor : Color.primary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(option.label)
                            Spacer(minLength: 12)
                            if selected == option.value { Image(systemName: "checkmark").foregroundStyle(MMTheme.accent) }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, rowVerticalPadding)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(highlighted == option.value ? Color.primary.opacity(0.12) : .clear,
                                in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected == option.value ? .isSelected : [])
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(list)) } action: { frame in
                    if measure { frames[option.value] = frame }
                }
            }
        }
    }
}

extension View {
    @ViewBuilder
    func appCopyable(_ text: String) -> some View {
        if AppSettings.shared.hapticsEnabled {
            self.textSelection(.enabled)
        } else {
            self.modifier(QuietCopyAction(text: text))
        }
    }
}

/// 原生菜单实际展开时才反馈，避免额外的轻点识别器和取消时误反馈。
class FeedbackMenuButton: UIButton {
    func setDeferredMenu(title: String = "", items: @escaping () -> [UIAction]) {
        let options = UIDeferredMenuElement.uncached { complete in complete(items()) }
        preferredMenuElementOrder = .fixed
        menu = UIMenu(title: title, children: [options])
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        AppHaptics.navigationRowOpened()
    }
}

private struct NativeOptionMenu: UIViewRepresentable {
    let title: String
    let currentLabel: String
    let items: () -> [UIAction]

    final class MenuButton: FeedbackMenuButton {
        var menuItems: (() -> [UIAction])?

        override func menuAttachmentPoint(for configuration: UIContextMenuConfiguration) -> CGPoint {
            let inset = min(5, bounds.width / 2)
            let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? bounds.minX + inset : bounds.maxX - inset
            return CGPoint(x: x, y: bounds.midY)
        }
    }

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .custom)
        var face = UIButton.Configuration.plain()
        face.contentInsets = .zero
        face.baseForegroundColor = UIColor(MMTheme.accent)
        face.image = UIImage(systemName: "chevron.up.chevron.down",
                             withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2, scale: .medium))
        face.imagePlacement = .trailing
        face.imagePadding = 4
        face.titleLineBreakMode = .byTruncatingTail
        button.configuration = face
        button.contentHorizontalAlignment = .trailing
        button.showsMenuAsPrimaryAction = true
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MenuButton, context: Context) -> CGSize? {
        let natural = uiView.intrinsicContentSize
        let width = max(44, natural.width)
        return CGSize(width: min(width, proposal.width ?? width), height: max(44, natural.height))
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.menuItems = items
        if button.configuration?.title != currentLabel {
            UIView.performWithoutAnimation {
                button.configuration?.title = currentLabel
                button.layoutIfNeeded()
            }
        }
        if button.menu?.title != title {
            button.setDeferredMenu(title: title) { [weak button] in button?.menuItems?() ?? [] }
        }
        button.isEnabled = context.environment.isEnabled
        button.accessibilityLabel = title
        button.accessibilityValue = currentLabel
    }
}
