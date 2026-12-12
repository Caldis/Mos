//
//  CompiledButtonPolicy.swift
//  Mos
//  预编译的不可变按键策略表与含 byDevice 预留槽位的两级活跃策略容器
//

import Cocoa

/// Precompiled, immutable button policy consumed on the hot path.
/// All custom cache preparation, unknown-action filtering, trigger indexing, and
/// fast-path capability flags are computed offline whenever Options change.
struct CompiledButtonPolicy {
    let mode: ButtonAppPolicyMode
    /// All bindings with `prepareCustomCache()` already applied (for diagnostics/inspection compatibility).
    let allBindings: [ButtonBinding]
    /// Enabled bindings with a valid resolvable action, indexed by (EventType, code).
    let enabledBindingsByTriggerKey: [ButtonBindingTriggerKey: [ButtonBinding]]
    let isPassthrough: Bool
    let isEmpty: Bool
    let hasKeyboardTriggers: Bool
    let hasVirtualModifierActions: Bool
    let hasMosScrollBindings: Bool
    let hasLogiActions: Bool

    static let disabled = CompiledButtonPolicy(
        mode: .disabled,
        allBindings: [],
        enabledBindingsByTriggerKey: [:],
        isPassthrough: true,
        isEmpty: true,
        hasKeyboardTriggers: false,
        hasVirtualModifierActions: false,
        hasMosScrollBindings: false,
        hasLogiActions: false
    )

    static let emptyInherit = CompiledButtonPolicy(
        mode: .inherit,
        allBindings: [],
        enabledBindingsByTriggerKey: [:],
        isPassthrough: true,
        isEmpty: true,
        hasKeyboardTriggers: false,
        hasVirtualModifierActions: false,
        hasMosScrollBindings: false,
        hasLogiActions: false
    )

    static func compile(
        mode: ButtonAppPolicyMode,
        rawBindings: [ButtonBinding],
        actionResolver: (ButtonBinding) -> ResolvedAction? = { binding in
            ShortcutExecutor.shared.resolveAction(named: binding.systemShortcutName, binding: binding)
        }
    ) -> CompiledButtonPolicy {
        if mode == .disabled {
            return .disabled
        }

        var preparedAll: [ButtonBinding] = []
        preparedAll.reserveCapacity(rawBindings.count)

        var groupedEnabled: [ButtonBindingTriggerKey: [ButtonBinding]] = [:]
        var enabledCount = 0
        var hasKeyboardTriggers = false
        var hasVirtualModifierActions = false
        var hasMosScrollBindings = false
        var hasLogiActions = false

        for raw in rawBindings {
            var binding = raw
            binding.prepareCustomCache()
            preparedAll.append(binding)

            guard binding.isEnabled else { continue }
            guard let resolvedAction = actionResolver(binding) else { continue }

            enabledCount += 1
            let key = ButtonBindingTriggerKey(
                type: binding.triggerEvent.type,
                code: binding.triggerEvent.code
            )
            groupedEnabled[key, default: []].append(binding)

            if binding.triggerEvent.type == .keyboard {
                hasKeyboardTriggers = true
            }
            switch resolvedAction {
            case .customKey(let code, _):
                if KeyCode.modifierKeys.contains(code) {
                    hasVirtualModifierActions = true
                }
            case .mosScroll:
                hasMosScrollBindings = true
            case .logiAction:
                hasLogiActions = true
            case .customMouseButton, .mouseButton, .systemShortcut, .openTarget:
                break
            }
        }

        let isEmpty = (enabledCount == 0)
        return CompiledButtonPolicy(
            mode: mode,
            allBindings: preparedAll,
            enabledBindingsByTriggerKey: groupedEnabled,
            isPassthrough: isEmpty,
            isEmpty: isEmpty,
            hasKeyboardTriggers: hasKeyboardTriggers,
            hasVirtualModifierActions: hasVirtualModifierActions,
            hasMosScrollBindings: hasMosScrollBindings,
            hasLogiActions: hasLogiActions
        )
    }

    func enabledBindings(for type: EventType, code: UInt16) -> [ButtonBinding] {
        guard !isPassthrough else { return [] }
        return enabledBindingsByTriggerKey[ButtonBindingTriggerKey(type: type, code: code)] ?? []
    }

    /// Selects the single winning binding for `event` using strict deterministic precedence:
    /// 1. Matching trigger (type + code + deviceFilter + modifier rules)
    /// 2. Higher modifier specificity (more expected modifier bits)
    /// 3. Higher device-filter specificity (explicit vendorId+productId > single field > any device)
    /// 4. Stable declaration order on tie
    func winningBinding(
        for event: InputEvent,
        where predicate: ((ButtonBinding) -> Bool)? = nil
    ) -> ButtonBinding? {
        guard !isPassthrough else { return nil }
        guard let candidates = enabledBindingsByTriggerKey[ButtonBindingTriggerKey(type: event.type, code: event.code)],
              !candidates.isEmpty else {
            return nil
        }

        var bestBinding: ButtonBinding?
        var bestScore: (modifierPriority: Int, deviceSpecificity: Int) = (Int.min, Int.min)

        for binding in candidates {
            if let predicate, !predicate(binding) {
                continue
            }
            guard let modifierPriority = binding.triggerEvent.matchPriority(for: event) else {
                continue
            }
            let deviceSpecificity = Self.deviceSpecificity(of: binding.triggerEvent.deviceFilter)
            let score = (modifierPriority: modifierPriority, deviceSpecificity: deviceSpecificity)
            if score.modifierPriority > bestScore.modifierPriority ||
               (score.modifierPriority == bestScore.modifierPriority && score.deviceSpecificity > bestScore.deviceSpecificity) {
                bestBinding = binding
                bestScore = score
            }
        }
        return bestBinding
    }

    private static func deviceSpecificity(of filter: DeviceFilter?) -> Int {
        guard let filter else { return 0 }
        if filter.vendorId != nil && filter.productId != nil { return 2 }
        if filter.vendorId != nil || filter.productId != nil { return 1 }
        return 0
    }
}

/// Two-level active policy container keyed by frontmost application with a reserved `byDevice` table
/// so future per-device button overrides resolve in O(1) without changing hot-path callers.
struct ActivePolicyTable {
    let defaultPolicy: CompiledButtonPolicy
    let byDevice: [DeviceProfileKey: CompiledButtonPolicy]

    init(
        defaultPolicy: CompiledButtonPolicy,
        byDevice: [DeviceProfileKey: CompiledButtonPolicy] = [:]
    ) {
        self.defaultPolicy = defaultPolicy
        self.byDevice = byDevice
    }

    func policy(for device: DeviceProfileKey?) -> CompiledButtonPolicy {
        if byDevice.isEmpty {
            return defaultPolicy
        }
        if let device, let override = byDevice[device] {
            return override
        }
        return defaultPolicy
    }
}
