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

    // MARK: - 按钮绑定

    /// 容错解码 button binding 数组, 保留未识别条目原始 JSON.
    ///
    /// - 外层不是 JSON 数组 → 返回空, 视作配置丢失
    /// - 单个 binding 解析失败 → 收集到 unknownElements (raw JSON), 不丢
    ///
    /// 这种 per-binding 容错设计支持向前兼容: 未来 Mos 版本写入的未知 payload
    /// 不会导致整组绑定被擦掉, 也不会在 save 时被误删 (encodeButtonBindings
    /// 会把 unknownElements 重新拼回数组末尾).
    static func decodeButtonBindingsWithUnknowns(
        from data: Data
    ) -> (bindings: [ButtonBinding], unknownElements: [Any]) {
        guard let elements = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            NSLog("Button bindings data is not a JSON array, returning empty")
            return (bindings: [], unknownElements: [])
        }
        var bindings: [ButtonBinding] = []
        var unknown: [Any] = []
        for element in elements {
            guard JSONSerialization.isValidJSONObject(element),
                  let elementData = try? JSONSerialization.data(withJSONObject: element) else {
                continue   // 完全损坏的元素 (e.g. JSON null 顶级), 真正丢掉
            }
            if let binding = try? decoder.decode(ButtonBinding.self, from: elementData) {
                bindings.append(binding)
            } else {
                unknown.append(element)
            }
        }
        if !unknown.isEmpty {
            NSLog("Preserved \(unknown.count) unparseable button binding(s) for round-trip (likely from a future Mos version)")
        }
        return (bindings: bindings, unknownElements: unknown)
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
}
