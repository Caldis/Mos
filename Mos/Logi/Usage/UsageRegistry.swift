import Foundation

/// Registry of MosCode usages declared by preference panels and the bootstrap.
/// Push API: `setUsage(source:codes:)` and `setUsage(source:requirements:)`.
/// Coalesces multiple updates in the same main-queue task into one recompute.
final class UsageRegistry {

    private let sessionProvider: () -> [LogiDeviceSession]
    private let onRecompute: () -> Void   // test hook; production uses the closure-default below

    init(sessionProvider: @escaping () -> [LogiDeviceSession],
         onRecompute: @escaping () -> Void = {}) {
        self.sessionProvider = sessionProvider
        self.onRecompute = onRecompute
    }

    private var requirementSources: [UsageSource: Set<UsageRequirement>] = [:]
    private var aggregatedCache: Set<UInt16> = []
    private var aggregatedRequirementsCache: Set<UsageRequirement> = []
    private var aggregatedDirty: Bool = true
    private var recomputeScheduled: Bool = false

    /// Test-only accessors.
    #if DEBUG
    var sourcesForTests: [UsageSource: Set<UInt16>] {
        return requirementSources.mapValues { Set($0.map { $0.code }) }
    }

    var requirementsForTests: [UsageSource: Set<UsageRequirement>] {
        return requirementSources
    }
    #endif

    func setUsage(source: UsageSource, codes: Set<UInt16>) {
        let requirements = Set(codes.map { UsageRequirement(code: $0, deviceFilter: nil) })
        setUsage(source: source, requirements: requirements)
    }

    func setUsage(source: UsageSource, requirements: Set<UsageRequirement>) {
        #if DEBUG
        precondition(Thread.isMainThread, "UsageRegistry is main-thread-only")
        let codes = Set(requirements.map { $0.code })
        LogiTrace.log("[Usage] setUsage requested source=\(source) codes=\(LogiTrace.codes(codes))")
        #endif
        let existing = requirementSources[source]
        if existing == requirements {
            #if DEBUG
            LogiTrace.log("[Usage] setUsage ignored unchanged source=\(source)")
            #endif
            return
        }
        if existing == nil && requirements.isEmpty {
            #if DEBUG
            LogiTrace.log("[Usage] setUsage ignored empty new source=\(source)")
            #endif
            return
        }
        if requirements.isEmpty {
            requirementSources.removeValue(forKey: source)
        } else {
            requirementSources[source] = requirements
        }
        aggregatedDirty = true
        scheduleRecompute()
    }

    func usages(of code: UInt16) -> [UsageSource] {
        return requirementSources.compactMap { source, reqs in
            reqs.contains(where: { $0.code == code }) ? source : nil
        }
    }

    var aggregatedCacheIsEmpty: Bool {
        if aggregatedDirty { return requirementSources.values.allSatisfy { $0.isEmpty } }
        return aggregatedCache.isEmpty
    }

    /// Computes the set of MosCodes that apply to a specific connected device (or paired receiver slot device).
    func codesForDevice(_ device: InputDevice?, alternateDevice: InputDevice? = nil) -> Set<UInt16> {
        refreshAggregateIfNeeded()
        var codes: Set<UInt16> = []
        for req in aggregatedRequirementsCache {
            if req.matches(device) || (alternateDevice != nil && req.matches(alternateDevice)) {
                codes.insert(req.code)
            }
        }
        return codes
    }

    private func refreshAggregateIfNeeded() {
        guard aggregatedDirty else { return }
        var allReqs: Set<UsageRequirement> = []
        var allCodes: Set<UInt16> = []
        for reqs in requirementSources.values {
            allReqs.formUnion(reqs)
            for req in reqs {
                allCodes.insert(req.code)
            }
        }
        aggregatedRequirementsCache = allReqs
        aggregatedCache = allCodes
        aggregatedDirty = false
    }

    private func scheduleRecompute() {
        if recomputeScheduled { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in self?.runRecompute() }
    }

    private func runRecompute() {
        recomputeScheduled = false
        refreshAggregateIfNeeded()
        #if DEBUG
        LogiTrace.log("[Usage] recompute aggregate=\(LogiTrace.codes(aggregatedCache)) sources=\(requirementSources.count) sessions=\(sessionProvider().count)")
        #endif
        for session in sessionProvider() where session.isHIDPPCandidate {
            session.applyUsage { device, alternate in
                self.codesForDevice(device, alternateDevice: alternate)
            }
        }
        onRecompute()
    }

    /// Manual prime for newly-ready sessions.
    func primeSession(_ session: LogiDeviceSession) {
        refreshAggregateIfNeeded()
        #if DEBUG
        LogiTrace.log("[Usage] primeSession device=\(session.deviceInfo.name) aggregate=\(LogiTrace.codes(aggregatedCache))")
        #endif
        session.applyUsage { device, alternate in
            self.codesForDevice(device, alternateDevice: alternate)
        }
    }
}
