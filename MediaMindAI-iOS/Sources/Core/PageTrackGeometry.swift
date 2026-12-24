import Foundation

/// A touch stays undecided for as long as the user holds the thumb. Only its
/// first deliberate movement decides between scrubbing and scrolling the form.
struct SegmentDrag {
    enum Direction { case undecided, vertical, horizontal }

    let origin: Int
    let count: Int
    let width: CGFloat
    let rightToLeft: Bool
    private let start: CGPoint
    private(set) var direction = Direction.undecided
    private var previousX: CGFloat
    private var previousTime: TimeInterval
    private var speed: CGFloat = 0

    init?(origin: Int, count: Int, width: CGFloat, rightToLeft: Bool, start: CGPoint, time: TimeInterval) {
        guard count > 1, (0..<count).contains(origin), width > 0 else { return nil }
        self.origin = origin
        self.count = count
        self.width = width
        self.rightToLeft = rightToLeft
        self.start = start
        previousX = start.x
        previousTime = time
    }

    var startedOnThumb: Bool {
        PageTrackGeometry.hitsThumb(at: start.x, position: CGFloat(origin), width: width,
                                    count: count, rightToLeft: rightToLeft)
    }

    private func position(at x: CGFloat) -> CGFloat {
        PageTrackGeometry.dragPosition(startX: start.x, x: x, origin: origin, width: width,
                                       count: count, rightToLeft: rightToLeft)
    }

    /// Preview only the nearest segment. A short swipe can still qualify at release.
    mutating func move(to point: CGPoint, time: TimeInterval) -> Int? {
        if direction == .undecided {
            let dx = abs(point.x - start.x)
            let dy = abs(point.y - start.y)
            guard max(dx, dy) >= 6 else { return nil }
            direction = dx > dy ? .horizontal : .vertical
        }
        guard direction == .horizontal else { return nil }
        if time > previousTime {
            speed = (point.x - previousX) / CGFloat(time - previousTime)
        }
        previousX = point.x
        previousTime = time
        return Int(position(at: point.x).rounded())
    }

    func target(at x: CGFloat, time: TimeInterval, native: Int? = nil, releasedInside: Bool = true) -> Int {
        guard direction == .horizontal else { return origin }
        // UIKit can revert to the original selection outside the track. Keep using
        // horizontal travel there, just as for a drag that started on the thumb.
        if releasedInside, let native, (0..<count).contains(native),
           !startedOnThumb {
            return native
        }
        // Stopping on the track must not turn a previous flick into a new selection.
        let velocity = time - previousTime > 0.10 ? 0 : speed
        return SwipeLanding.segment(position: position(at: x), origin: origin, count: count,
                                    cell: width / CGFloat(count), speed: rightToLeft ? -velocity : velocity)
    }
}

/// Distances are measured in points, in the logical direction of increasing page numbers.
enum SwipeLanding {
    static func segment(position: CGFloat, origin: Int, count: Int, cell: CGFloat, speed: CGFloat = 0) -> Int {
        guard count > 1, cell > 0 else { return origin }
        let delta = position - CGFloat(origin)
        let distance = abs(delta) * cell
        let threshold = min(40, cell * 0.24)
        let flick = abs(speed) >= 350 && delta * speed > 0 && distance >= 14
        guard distance >= threshold || flick else { return origin }
        // Lower only the first crossing. A long drag still lands on the indicated segment.
        let step = max(1, Int(abs(delta).rounded()))
        return min(count - 1, max(0, origin + (delta < 0 ? -step : step)))
    }

    /// 详情只在明确横滑且有相邻页时接管；首卡没有上一页时让出返回手势。
    static func canPageDetail(index: Int, count: Int, horizontal: CGFloat, vertical: CGFloat) -> Bool {
        guard count > 1, index >= 0, index < count, abs(horizontal) > abs(vertical) * 1.4 else { return false }
        return horizontal > 0 ? index < count - 1 : index > 0
    }

    static func season(index: Int, count: Int, startX: CGFloat, horizontal: CGFloat, vertical: CGFloat) -> Int? {
        guard startX >= 24, abs(horizontal) > 40, abs(horizontal) > abs(vertical) * 1.2 else { return nil }
        let target = index + (horizontal > 0 ? 1 : -1)
        return (0..<count).contains(target) ? target : nil
    }

    static func pageStep(travel: CGFloat, width: CGFloat, speed: CGFloat) -> Int {
        guard width > 0 else { return 0 }
        let flick = abs(speed) >= 350 && travel * speed > 0 && abs(travel) >= 18
        guard abs(travel) >= min(56, width * 0.16) || flick else { return 0 }
        return travel > 0 ? 1 : -1
    }

    static func page(start: CGFloat, travel: CGFloat, width: CGFloat, speed: CGFloat) -> Int {
        guard width > 0 else { return start >= 0.5 ? 1 : 0 }
        let step = pageStep(travel: travel, width: width, speed: speed)
        if step != 0 { return step > 0 ? 1 : 0 }
        return start + travel / width >= 0.5 ? 1 : 0
    }
}

enum PageTrackGeometry {
    static func dragPosition(startX: CGFloat, x: CGFloat, origin: Int, width: CGFloat,
                             count: Int, rightToLeft: Bool) -> CGFloat {
        guard count > 1, width > 0 else { return CGFloat(origin) }
        let cell = width / CGFloat(count)
        let grip = center(for: CGFloat(origin), width: width, count: count, rightToLeft: rightToLeft) - startX
        let adjusted = x + (abs(grip) <= cell / 2 ? grip : 0)
        return index(at: adjusted, width: width, count: count, rightToLeft: rightToLeft)
    }

    static func hitsThumb(at x: CGFloat, position: CGFloat, width: CGFloat, count: Int, rightToLeft: Bool) -> Bool {
        guard count > 1, width > 0 else { return false }
        let middle = center(for: position, width: width, count: count, rightToLeft: rightToLeft)
        return abs(x - middle) < width / (2 * CGFloat(count))
    }

    static func index(at x: CGFloat, width: CGFloat, count: Int, rightToLeft: Bool) -> CGFloat {
        guard width > 0, count > 1 else { return 0 }
        let fraction = rightToLeft ? 1 - x / width : x / width
        return min(CGFloat(count - 1), max(0, fraction * CGFloat(count) - 0.5))
    }

    static func center(for index: CGFloat, width: CGFloat, count: Int, rightToLeft: Bool) -> CGFloat {
        let cell = width / CGFloat(max(1, count))
        let x = (index + 0.5) * cell
        return rightToLeft ? width - x : x
    }
}

/// Capture the viewport once per tap. Both the height and the scroll distance
/// use the same eased fraction, including when a tap reverses a partial reveal.
struct EpisodeRevealTravel {
    let start: CGFloat
    let offset: CGFloat
    let spaceBelow: CGFloat
    let roomAbove: CGFloat
    let remainingScroll: CGFloat  // Negative when the content is shorter than the viewport.
    let minimumOffset: CGFloat

    static func height(natural: CGFloat, progress: CGFloat) -> CGFloat {
        natural * min(1, max(0, progress))
    }

    func position(height: CGFloat, progress: CGFloat) -> CGFloat {
        if progress > start {
            let needed = max(0, height - spaceBelow)
            let shift = min(needed, roomAbove, height * (1 - start))
            // The display link fires before the list lays out this frame. Use the
            // corresponding new bottom, not the previous frame's contentSize.
            let available = max(0, remainingScroll + height * (progress - start))
            return offset + min(available, shift * ((progress - start) / (1 - start)))
        }
        guard progress < start else { return offset }
        // Only follow the bottom when closing would put the viewport past it.
        let shift = min(max(0, height * start - remainingScroll), max(0, offset - minimumOffset))
        return offset - shift * ((start - progress) / start)
    }
}
