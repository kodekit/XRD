import Foundation

/// Picks the picture quality from what the connection delivers. Moves down quickly and up slowly,
/// and never goes above the quality that the user chose.
public struct AdaptiveController: Sendable {
    public private(set) var level: Quality
    public var ceiling: Quality { didSet { level = min(level, ceiling) } }
    private var bad = 0, good = 0

    public init(ceiling: Quality) {
        self.ceiling = ceiling
        level = ceiling
    }

    /// Call about once a second. `receiveTime`: how long the slowest update took to arrive in that second, 0 if there was none.
    /// saturated: the network was busy most of that second.
    /// Returns the new level when it changed.
    public mutating func sample(latency: Double?, receiveTime: Double, saturated: Bool = false) -> Quality? {
        let rtt = latency ?? 0
        if receiveTime > 250 || rtt > 300 || saturated {
            (bad, good) = (bad + 1, 0)
        } else if receiveTime < 80, rtt < 120 {
            (bad, good) = (0, good + 1)
        } else {
            (bad, good) = (0, 0)
        }
        let step = receiveTime > 1000 ? 1 : 2
        if bad >= step, let lower = Quality(rawValue: level.rawValue - 1) {
            bad = 0
            level = lower
            return level
        }
        if good >= 8, level < ceiling, let higher = Quality(rawValue: level.rawValue + 1) {
            good = 0
            level = higher
            return level
        }
        return nil
    }
}
