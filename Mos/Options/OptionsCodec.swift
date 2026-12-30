//
//  OptionsCodec.swift
//  Mos
//  持久化编解码纯函数: 供 Options 与 CLI 离线路径共用, 不持有状态、不触碰 UI
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

enum OptionsCodec {

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    // MARK: - 滚动热键

    /// 加载滚动热键 (支持从旧版 Int 格式迁移, 迁移时写回新格式)
    /// - 配置已存在但键缺失: 用户主动清除, 返回 nil
    /// - 配置不存在 (首次启动): 返回默认值
    static func loadScrollHotkey(
        from defaults: UserDefaults,
        forKey key: String,
        default defaultValue: ScrollHotkey?
    ) -> ScrollHotkey? {
        let rawValue = defaults.object(forKey: key)

        // 新格式: Data (JSON encoded ScrollHotkey)
        if let data = rawValue as? Data {
            do {
                return try decoder.decode(ScrollHotkey.self, from: data)
            } catch {
                NSLog("Failed to decode ScrollHotkey for \(key): \(error), using default")
                return defaultValue
            }
        }

        // 旧格式迁移: Int (keyboard keyCode only)
        if let intValue = rawValue as? Int {
            let hotkey = ScrollHotkey(type: .keyboard, code: UInt16(intValue))
            saveScrollHotkey(hotkey, to: defaults, forKey: key)
            return hotkey
        }

        let optionsExist = defaults.object(forKey: OptionItem.General.OptionsExist) != nil
        return optionsExist ? nil : defaultValue
    }

    /// 保存滚动热键 (nil 表示清除)
    static func saveScrollHotkey(_ hotkey: ScrollHotkey?, to defaults: UserDefaults, forKey key: String) {
        guard let hotkey = hotkey else {
            defaults.removeObject(forKey: key)
            return
        }
        do {
            let data = try encoder.encode(hotkey)
            defaults.set(data, forKey: key)
        } catch {
            NSLog("Failed to encode ScrollHotkey for \(key): \(error), skipping save")
        }
    }

    // MARK: - Raw JSON Bridge (用于 Codable 内部容错往返)

    enum RawJSONValue: Codable {
        case null
        case bool(Bool)
        case int(Int64)
        case double(Double)
        case string(String)
        case array([RawJSONValue])
        case object([String: RawJSONValue])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let boolValue = try? container.decode(Bool.self) {
                self = .bool(boolValue)
            } else if let intValue = try? container.decode(Int64.self) {
                self = .int(intValue)
            } else if let doubleValue = try? container.decode(Double.self) {
                self = .double(doubleValue)
            } else if let stringValue = try? container.decode(String.self) {
                self = .string(stringValue)
            } else if let arrayValue = try? container.decode([RawJSONValue].self) {
                self = .array(arrayValue)
            } else if let objectValue = try? container.decode([String: RawJSONValue].self) {
                self = .object(objectValue)
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .null:
                try container.encodeNil()
            case let .bool(value):
                try container.encode(value)
            case let .int(value):
                try container.encode(value)
            case let .double(value):
                try container.encode(value)
            case let .string(value):
                try container.encode(value)
            case let .array(values):
                try container.encode(values)
            case let .object(dict):
                try container.encode(dict)
            }
        }

        func toFoundationObject() -> Any {
            switch self {
            case .null:
                return NSNull()
            case let .bool(value):
                return value
            case let .int(value):
                return value
            case let .double(value):
                return value
            case let .string(value):
                return value
            case let .array(values):
                return values.map { $0.toFoundationObject() }
            case let .object(dict):
                var result: [String: Any] = [:]
                result.reserveCapacity(dict.count)
                for (key, value) in dict {
                    result[key] = value.toFoundationObject()
                }
                return result
            }
        }

        init?(foundationObject: Any) {
            switch foundationObject {
            case is NSNull:
                self = .null
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    self = .bool(number.boolValue)
                } else {
                    let doubleVal = number.doubleValue
                    let intVal = number.int64Value
                    if Double(intVal) == doubleVal {
                        self = .int(intVal)
                    } else {
                        self = .double(doubleVal)
                    }
                }
            case let text as String:
                self = .string(text)
            case let array as [Any]:
                var mapped: [RawJSONValue] = []
                mapped.reserveCapacity(array.count)
                for element in array {
                    guard let converted = RawJSONValue(foundationObject: element) else { return nil }
                    mapped.append(converted)
                }
                self = .array(mapped)
            case let dict as [String: Any]:
                var mapped: [String: RawJSONValue] = [:]
                mapped.reserveCapacity(dict.count)
                for (key, value) in dict {
                    guard let converted = RawJSONValue(foundationObject: value) else { return nil }
                    mapped[key] = converted
                }
                self = .object(mapped)
            default:
                return nil
            }
        }
    }

    // MARK: - 按钮绑定

    /// 容错解码 button binding 数组, 保留未识别条目原始 JSON 及其相对索引.
    static func decodeButtonBindingsWithIndexedUnknowns(
        from data: Data
    ) -> (bindings: [ButtonBinding], unknownItems: [PreservedUnknownItem]) {
        guard let elements = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            NSLog("Button bindings data is not a JSON array, returning empty")
            return (bindings: [], unknownItems: [])
        }
        return decodeButtonBindingsWithIndexedUnknowns(fromJSONArray: elements)
    }

    static func decodeButtonBindingsWithIndexedUnknowns(
        fromJSONArray elements: [Any]
    ) -> (bindings: [ButtonBinding], unknownItems: [PreservedUnknownItem]) {
        var bindings: [ButtonBinding] = []
        var unknown: [PreservedUnknownItem] = []
        for (index, element) in elements.enumerated() {
            guard JSONSerialization.isValidJSONObject(element),
                  let elementData = try? JSONSerialization.data(withJSONObject: element) else {
                continue   // 完全损坏的元素 (e.g. JSON null 顶级), 真正丢掉
            }
            if let binding = try? decoder.decode(ButtonBinding.self, from: elementData) {
                bindings.append(binding)
            } else {
                unknown.append(PreservedUnknownItem(originalIndex: index, rawJSON: element))
            }
        }
        if !unknown.isEmpty {
            NSLog("Preserved \(unknown.count) unparseable button binding(s) for round-trip (likely from a future Mos version)")
        }
        return (bindings: bindings, unknownItems: unknown)
    }

    /// 容错解码 button binding 数组, 保留未识别条目原始 JSON (既有接口).
    static func decodeButtonBindingsWithUnknowns(
        from data: Data
    ) -> (bindings: [ButtonBinding], unknownElements: [Any]) {
        let result = decodeButtonBindingsWithIndexedUnknowns(from: data)
        return (bindings: result.bindings, unknownElements: result.unknownItems.map(\.rawJSON))
    }

    /// 编码 button binding 数组, 按原索引顺序合并保留的未知元素 (不丢弃未来版本数据).
    static func encodeButtonBindings(
        _ bindings: [ButtonBinding],
        mergingIndexedUnknowns unknownItems: [PreservedUnknownItem]
    ) throws -> Data {
        let merged = try mergedButtonBindingJSONArray(bindings, mergingIndexedUnknowns: unknownItems)
        return try JSONSerialization.data(withJSONObject: merged)
    }

    static func mergedButtonBindingJSONArray(
        _ bindings: [ButtonBinding],
        mergingIndexedUnknowns unknownItems: [PreservedUnknownItem]
    ) throws -> [Any] {
        let knownData = try encoder.encode(bindings)
        guard var merged = try JSONSerialization.jsonObject(with: knownData) as? [Any] else {
            throw NSError(domain: "OptionsCodec", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to round-trip known bindings to JSON array"
            ])
        }
        if !unknownItems.isEmpty {
            let sortedUnknowns = unknownItems.sorted { $0.originalIndex < $1.originalIndex }
            for item in sortedUnknowns {
                let targetIndex = min(max(0, item.originalIndex), merged.count)
                merged.insert(item.rawJSON, at: targetIndex)
            }
        }
        return merged
    }

    /// 编码 button binding 数组, 把保留的未知元素拼回末尾 (不丢弃未来版本数据)
    static func encodeButtonBindings(_ bindings: [ButtonBinding], mergingUnknowns unknownElements: [Any]) throws -> Data {
        let knownData = try encoder.encode(bindings)
        guard var merged = try JSONSerialization.jsonObject(with: knownData) as? [Any] else {
            throw NSError(domain: "OptionsCodec", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to round-trip known bindings to JSON array"
            ])
        }
        merged.append(contentsOf: unknownElements)
        return try JSONSerialization.data(withJSONObject: merged)
    }

    // MARK: - 应用列表 (分层容错 + 去重)

    struct DecodedApplicationsResult {
        let applications: [Application]
        let unknownElements: [Any]
        let deduplicatedPaths: [String]
        let wasOuterArrayValid: Bool
    }

    /// 分层容错解码 applications 数组:
    /// - 单条 Application 解码失败或未来格式不兼容 → 保留到 unknownElements, 不清空其他合法应用
    /// - 单条 Application 内部含未知 ButtonBinding → 由 Application.init(from:) 保留到单应用 preservedUnknownButtonBindings
    /// - 重复 path → 按最后生效项去重, 避免运行时 / CLI / UI 命中分歧
    static func decodeApplicationsWithUnknowns(from data: Data) -> DecodedApplicationsResult {
        guard let elements = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            NSLog("Applications data is not a JSON array, returning empty")
            return DecodedApplicationsResult(
                applications: [],
                unknownElements: [],
                deduplicatedPaths: [],
                wasOuterArrayValid: false
            )
        }
        var decoded: [Application] = []
        var unknowns: [Any] = []
        for element in elements {
            guard JSONSerialization.isValidJSONObject(element),
                  let elementData = try? JSONSerialization.data(withJSONObject: element) else {
                continue
            }
            if let app = try? decoder.decode(Application.self, from: elementData), !app.path.isEmpty {
                app.scroll.restoreLegacyTrackpadDuration()
                decoded.append(app)
            } else {
                unknowns.append(element)
            }
        }
        if !unknowns.isEmpty {
            NSLog("Preserved \(unknowns.count) unparseable application entry(s) for round-trip")
        }
        let dedup = deduplicateApplications(decoded)
        return DecodedApplicationsResult(
            applications: dedup.applications,
            unknownElements: unknowns,
            deduplicatedPaths: dedup.removedDuplicatePaths,
            wasOuterArrayValid: true
        )
    }

    /// 按 path 去重 (保留最后一条, 对齐历史 EnhanceArray 字典索引语义).
    static func deduplicateApplications(
        _ applications: [Application]
    ) -> (applications: [Application], removedDuplicatePaths: [String]) {
        var lastIndexByPath: [String: Int] = [:]
        for (index, app) in applications.enumerated() {
            lastIndexByPath[app.path] = index
        }
        var result: [Application] = []
        var removedPaths: [String] = []
        result.reserveCapacity(applications.count)
        for (index, app) in applications.enumerated() {
            if lastIndexByPath[app.path] == index {
                result.append(app)
            } else {
                removedPaths.append(app.path)
            }
        }
        return (applications: result, removedDuplicatePaths: removedPaths)
    }

    static func encodeApplications(
        _ applications: [Application],
        mergingUnknowns unknownElements: [Any]
    ) throws -> Data {
        let knownData = try encoder.encode(applications)
        guard var merged = try JSONSerialization.jsonObject(with: knownData) as? [Any] else {
            throw NSError(domain: "OptionsCodec", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to round-trip known applications to JSON array"
            ])
        }
        merged.append(contentsOf: unknownElements)
        return try JSONSerialization.data(withJSONObject: merged)
    }
}
