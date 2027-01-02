import Cocoa
import QuartzCore

enum ScrollSceneAction: Equatable {
    case standard
    case globalNative
    case underlyingNative
    case ownerAdapter
}

struct ScrollSceneRegion: Equatable {
    static let lifetime: CFTimeInterval = 2.5
    let id: ScrollSceneID
    let action: ScrollSceneAction
    let bounds: CGRect
    let owner: pid_t
    let priority: Int
    let expires: CFTimeInterval
    var targetPID: pid_t?

    static func resolve<S: Sequence>(_ regions: S, at time: CFTimeInterval) -> Self? where S.Element == Self {
        var best: Self?
        var ambiguous = false
        for region in regions where region.expires > time {
            if let current = best, current.priority >= region.priority {
                if current.priority == region.priority && !current.coversSameTarget(as: region) {
                    ambiguous = true
                }
                continue
            }
            best = region
            ambiguous = false
        }
        return ambiguous ? nil : best
    }

    func coversSameTarget(as other: Self?) -> Bool {
        action == other?.action && bounds == other?.bounds && owner == other?.owner && targetPID == other?.targetPID
    }
}

/// Both taps and regional publication run on the main run loop.
/// Only the global flag can change concurrently, even while the main thread is busy.
enum ScrollSceneRouter {
    private static var revision: UInt64 = 0
    private static var region: ScrollSceneRegion?

    static func publish(_ next: ScrollSceneRegion?) {
        dispatchPrecondition(condition: .onQueue(.main))
        region = next
        revision = revision == UInt64.max >> 1 ? 1 : revision + 1
        MosScrollSceneSetRegion(next == nil ? 0 : revision)
    }

    @inline(__always)
    static func action(for event: CGEvent) -> ScrollSceneAction {
        let word = MosScrollSceneRead()
        if word == 0 { return .standard }
        if word & 1 != 0 { return .globalNative }
        guard word >> 1 == revision, let region, region.bounds.contains(event.location),
              CACurrentMediaTime() < region.expires else { return .standard }
        // A capture tool can also generate wheel events for automatic scrolling.
        if region.action == .underlyingNative && event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(region.owner) {
            return .standard
        }
        return region.action
    }
}
