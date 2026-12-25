import Foundation

enum TrackpadEdge { case left, right, top, bottom }

/// One finger resting on the trackpad. Coordinates are 0…1 with the origin in the bottom left corner.
struct TrackpadTouch {
    let id: Int
    let x: Double
    let y: Double
}

enum EdgeEvent: Equatable {
    /// A single finger landed in an edge strip; nothing is decided yet.
    case touched
    /// The finger started sliding along the edge.
    case began(TrackpadEdge)
    /// Movement since the last event as a fraction of the trackpad (right / up is positive).
    case slid(TrackpadEdge, Double)
    /// The finger rested on the top edge without moving.
    case heldTop
    case ended(TrackpadEdge)
}

/// Turns raw finger positions of one trackpad into edge gestures. A gesture must *start* in an edge strip, use exactly
/// one finger and run along that edge; everything else (pointing, scrolling, resting palms) is left alone until all
/// fingers are lifted. No AppKit in here on purpose.
final class EdgeRecognizer {
    private enum Phase {
        case idle
        case pending(start: TrackpadTouch, time: Double)
        case active(edge: TrackpadEdge, last: TrackpadTouch)
        case ignoring
    }

    /// Edges that react.
    var edges: Set<TrackpadEdge> = []
    /// Width of the edge strips in millimetres.
    var stripWidth = 8.0
    private let width: Double, height: Double   // mm
    private var phase = Phase.idle

    private let slideStart = 4.0      // mm of travel before a slide is recognized
    private let holdTolerance = 1.5   // mm
    private let holdTime = 0.8        // s

    init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    /// Drops the current gesture and ignores the trackpad until all fingers are lifted.
    func cancel() -> [EdgeEvent] {
        defer { phase = .ignoring }
        if case .active(let edge, _) = phase { return [.ended(edge)] }
        return []
    }

    func feed(_ touches: [TrackpadTouch], time: Double) -> [EdgeEvent] {
        guard let t = touches.first else {
            defer { phase = .idle }
            if case .active(let edge, _) = phase { return [.ended(edge)] }
            return []
        }
        guard touches.count == 1 else { return cancel() }

        switch phase {
        case .ignoring:
            return []

        case .idle:
            guard !strips(at: t).isEmpty else { phase = .ignoring; return [] }
            phase = .pending(start: t, time: time)
            return [.touched]

        case .pending(let start, let since):
            guard t.id == start.id else { return cancel() }
            let dx = abs(t.x - start.x) * width, dy = abs(t.y - start.y) * height
            let moved = hypot(dx, dy)
            let strips = strips(at: start)
            if moved < slideStart {
                if moved < holdTolerance, time - since >= holdTime, strips.contains(.top) {
                    phase = .ignoring
                    return [.heldTop]
                }
                return []
            }
            // In a corner the direction decides which of the two edges is meant.
            let edge = strips.first { e in
                switch e {
                case .left, .right: return dy > 1.5 * dx
                case .top, .bottom: return dx > 1.5 * dy
                }
            }
            guard let edge else { return cancel() }
            phase = .active(edge: edge, last: t)
            return [.began(edge)]

        case .active(let edge, let last):
            guard t.id == last.id else { return cancel() }
            phase = .active(edge: edge, last: t)
            let delta = edge == .left || edge == .right ? t.y - last.y : t.x - last.x
            return delta == 0 ? [] : [.slid(edge, delta)]
        }
    }

    private func strips(at t: TrackpadTouch) -> Set<TrackpadEdge> {
        var s: Set<TrackpadEdge> = []
        if t.x * width <= stripWidth { s.insert(.left) }
        if (1 - t.x) * width <= stripWidth { s.insert(.right) }
        if t.y * height <= stripWidth { s.insert(.bottom) }
        if (1 - t.y) * height <= stripWidth { s.insert(.top) }
        return s.intersection(edges)
    }
}
