//
//  ApplicationPolicyModels.swift
//  Mos
//  分应用策略模式枚举、配置版本号与未知条目保留结构
//

import Foundation

/// Persisted configuration schema versions stored under `OptionItem.General.SchemaVersion`.
enum OptionsSchemaVersion {
    /// Implicit version for configurations created before explicit versioning existed.
    static let legacyV1 = 1
    /// Explicit per-domain scroll/button modes, scroll allowlist membership, and layered fault tolerance.
    static let current = 2
}

/// Per-application scrolling policy mode (independent of `ButtonAppPolicyMode`).
enum ScrollAppPolicyMode: String, Codable, CaseIterable, Equatable {
    case inherit
    case custom
    case disabled
}

/// Per-application button policy mode (independent of `ScrollAppPolicyMode`).
enum ButtonAppPolicyMode: String, Codable, CaseIterable, Equatable {
    case inherit
    case custom
    case disabled
}

/// Unrecognized JSON element captured during fault-tolerant decoding so future-version
/// entries survive round-trip saves in their original relative position.
struct PreservedUnknownItem {
    let originalIndex: Int
    let rawJSON: Any
}
