// Mos/Logi/Usage/UsageSource.swift
import Foundation

public enum UsageSource: Hashable {
    case buttonBinding
    case globalScroll(ScrollRole)
    /// `key` is the stable identity used by Mos for the per-app entry.
    /// Currently `Application.path`. UsageSource does not require migration
    /// to bundleId; the key is opaque to UsageRegistry.
    case appScroll(key: String, role: ScrollRole)
    /// Per-application custom button bindings (static union across all `.custom` apps;
    /// no dynamic HID++ divert on app switch).
    case appButton(key: String)
}

public enum ScrollRole: Hashable, CaseIterable {
    case dash
    case toggle
    case block
}

/// Device-scoped hardware usage requirement for a MosCode.
/// `deviceFilter == nil` applies to every connected Logi device/slot.
struct UsageRequirement: Hashable {
    let code: UInt16
    let deviceFilter: DeviceFilter?

    init(code: UInt16, deviceFilter: DeviceFilter? = nil) {
        self.code = code
        self.deviceFilter = deviceFilter
    }

    func matches(_ device: InputDevice?) -> Bool {
        guard let filter = deviceFilter else { return true }
        return filter.matches(device)
    }
}
