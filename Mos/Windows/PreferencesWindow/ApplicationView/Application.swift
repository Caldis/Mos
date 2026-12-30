//
//  Application.swift
//  Mos
//  应用程序对象 (v2: 滚动域与按键域独立策略开关 + 独立配置草稿 + 逐条容错持久化)
//  Created by Caldis on 2018/2/20.
//  Copyright © 2018年 Caldis. All rights reserved.
//

import Cocoa

class Application: Codable, Equatable {

    // 持久化元版本 (不在 CLI 交互设置范围内)
    var schemaVersion: Int = OptionsSchemaVersion.current

    // 基础身份
    var path: String // executablePath or bundlePath
    var bundleIdentifier: String? = nil {
        didSet { Options.shared.markChanged(.application) }
    }
    var displayName: String? = "" {
        didSet { Options.shared.markChanged(.application) }
    }

    // 滚动域 (与按键域完全独立)
    var scrollMode: ScrollAppPolicyMode = .inherit {
        didSet { Options.shared.markChanged(.application) }
    }
    /// 仅在开启滚动白名单 (Options.shared.application.allowlist == true) 时生效:
    /// 决定该应用是否命中滚动白名单, 防止新增纯按键应用条目误开启滚动处理.
    var includedInScrollAllowlist: Bool = true {
        didSet { Options.shared.markChanged(.application) }
    }
    var scroll = OPTIONS_SCROLL_DEFAULT() {
        didSet { Options.shared.markChanged(.application) }
    }

    // 按键域 (与滚动域完全独立; 独立保存策略模式与绑定草稿)
    var buttonMode: ButtonAppPolicyMode = .inherit {
        didSet { Options.shared.markChanged(.application) }
    }
    var buttons = OPTIONS_BUTTONS_DEFAULT() {
        didSet { Options.shared.markChanged(.application) }
    }

    /// 单应用维度保留的未来版本未知按钮绑定 (非 Codable 瞬态缓存, encode 时按原相对位置合回).
    var preservedUnknownButtonBindings: [PreservedUnknownItem] = []

    /// 单应用维度保留的未来版本顶层未知字段 (降级回写时不丢失高版本扩展字段).
    var preservedExtraFields: [String: OptionsCodec.RawJSONValue] = [:]

    /// 单应用 buttons 容器内保留的未来版本未知字段 (除 `binding` 外的扩展字段).
    var preservedButtonsExtraFields: [String: OptionsCodec.RawJSONValue] = [:]

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
        init(_ raw: String) {
            self.stringValue = raw
            self.intValue = nil
        }
    }

    /// 滚动域继承开关兼容桥接 (不影响 buttonMode).
    var inherit: Bool {
        get { scrollMode == .inherit }
        set { scrollMode = newValue ? .inherit : .custom }
    }

    // CodingKeys (兼顾 v1 旧键 `inherit` 读写兼容)
    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case path
        case bundleIdentifier
        case displayName
        case inherit
        case scrollMode
        case includedInScrollAllowlist
        case scroll
        case buttonMode
        case buttons
    }

    // 初始化 (始终深拷贝传入容器, 避免与全局 Options.shared.scroll / .buttons 引用别名污染)
    init(
        path: String,
        bundleIdentifier: String? = nil,
        scroll: OPTIONS_SCROLL_DEFAULT? = nil,
        scrollMode: ScrollAppPolicyMode = .inherit,
        includedInScrollAllowlist: Bool = true,
        buttons: OPTIONS_BUTTONS_DEFAULT? = nil,
        buttonMode: ButtonAppPolicyMode = .inherit
    ) {
        self.schemaVersion = OptionsSchemaVersion.current
        self.path = path
        self.bundleIdentifier = bundleIdentifier
        self.scrollMode = scrollMode
        self.includedInScrollAllowlist = includedInScrollAllowlist
        self.scroll = scroll?.clone() ?? OPTIONS_SCROLL_DEFAULT()
        self.buttonMode = buttonMode
        self.buttons = buttons?.clone() ?? OPTIONS_BUTTONS_DEFAULT()
    }

    // MARK: - Codable (v1 + v2 兼容解码与分层容错)

    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? OptionsSchemaVersion.legacyV1
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""

        // 滚动域: 优先读取 v2 scrollMode; 缺失时按 v1 inherit 布尔映射
        if let explicitScrollMode = try container.decodeIfPresent(ScrollAppPolicyMode.self, forKey: .scrollMode) {
            scrollMode = explicitScrollMode
        } else {
            let legacyInherit = try container.decodeIfPresent(Bool.self, forKey: .inherit) ?? true
            scrollMode = legacyInherit ? .inherit : .custom
        }
        includedInScrollAllowlist = try container.decodeIfPresent(Bool.self, forKey: .includedInScrollAllowlist) ?? true
        scroll = try container.decodeIfPresent(OPTIONS_SCROLL_DEFAULT.self, forKey: .scroll) ?? OPTIONS_SCROLL_DEFAULT()

        // 保留顶层未来版本未知字段, 降级回写时无损合回
        let knownTopLevelKeys: Set<String> = [
            CodingKeys.schemaVersion.rawValue,
            CodingKeys.path.rawValue,
            CodingKeys.bundleIdentifier.rawValue,
            CodingKeys.displayName.rawValue,
            CodingKeys.inherit.rawValue,
            CodingKeys.scrollMode.rawValue,
            CodingKeys.includedInScrollAllowlist.rawValue,
            CodingKeys.scroll.rawValue,
            CodingKeys.buttonMode.rawValue,
            CodingKeys.buttons.rawValue,
        ]
        var extraTopLevel: [String: OptionsCodec.RawJSONValue] = [:]
        if let dynamicContainer = try? decoder.container(keyedBy: DynamicCodingKey.self) {
            for key in dynamicContainer.allKeys where !knownTopLevelKeys.contains(key.stringValue) {
                if let rawValue = try? dynamicContainer.decode(OptionsCodec.RawJSONValue.self, forKey: key) {
                    extraTopLevel[key.stringValue] = rawValue
                }
            }
        }
        preservedExtraFields = extraTopLevel

        // 按键域: 使用 RawJSONValue 逐条容错解码 buttons.binding, 防止单条未知/损坏绑定导致整应用或整表清空
        let explicitButtonMode = try container.decodeIfPresent(ButtonAppPolicyMode.self, forKey: .buttonMode)
        var decodedBindings: [ButtonBinding] = []
        var decodedUnknowns: [PreservedUnknownItem] = []
        var extraButtonsFields: [String: OptionsCodec.RawJSONValue] = [:]
        var hasExplicitButtonsObject = false

        if container.contains(.buttons) {
            let rawButtons = try container.decodeIfPresent(OptionsCodec.RawJSONValue.self, forKey: .buttons)
            if let rawButtons, case let .object(buttonsObject) = rawButtons {
                hasExplicitButtonsObject = true
                for (key, value) in buttonsObject where key != "binding" {
                    extraButtonsFields[key] = value
                }
                if let rawBindingValue = buttonsObject["binding"] {
                    if case let .array(rawBindingArray) = rawBindingValue {
                        let foundationArray = rawBindingArray.map { $0.toFoundationObject() }
                        let parsed = OptionsCodec.decodeButtonBindingsWithIndexedUnknowns(fromJSONArray: foundationArray)
                        decodedBindings = parsed.bindings
                        decodedUnknowns = parsed.unknownItems
                    }
                }
            }
        }

        buttons = OPTIONS_BUTTONS_DEFAULT(binding: decodedBindings)
        preservedUnknownButtonBindings = decodedUnknowns
        preservedButtonsExtraFields = extraButtonsFields

        if let explicitButtonMode {
            buttonMode = explicitButtonMode
        } else if !hasExplicitButtonsObject {
            // v1: buttons 缺失或为 null → 继承全局
            buttonMode = .inherit
        } else if decodedBindings.isEmpty && decodedUnknowns.isEmpty {
            // v1: buttons = { "binding": [] } → 禁用按键映射
            buttonMode = .disabled
        } else {
            // v1: buttons = { "binding": [非空] } → 独立绑定列表
            buttonMode = .custom
        }
    }

    func encode(to encoder: Encoder) throws {
        // 先写出未来版本顶层未知字段, 随后以已知字段覆写权威值
        if !preservedExtraFields.isEmpty {
            var dynamicContainer = encoder.container(keyedBy: DynamicCodingKey.self)
            for (key, value) in preservedExtraFields {
                try dynamicContainer.encode(value, forKey: DynamicCodingKey(key))
            }
        }

        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(max(schemaVersion, OptionsSchemaVersion.current), forKey: .schemaVersion)
        try container.encode(path, forKey: .path)
        try container.encodeIfPresent(bundleIdentifier, forKey: .bundleIdentifier)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        // 同步镜像写出旧键 inherit, 便于降级回旧版 Mos 时仍能保留原有滚动例外语义
        try container.encode(scrollMode == .inherit, forKey: .inherit)
        try container.encode(scrollMode, forKey: .scrollMode)
        try container.encode(includedInScrollAllowlist, forKey: .includedInScrollAllowlist)
        try container.encode(scroll, forKey: .scroll)
        try container.encode(buttonMode, forKey: .buttonMode)

        // 按原索引合并未知按钮绑定与 buttons 未来版本额外字段写回
        let mergedBindingsArray = try OptionsCodec.mergedButtonBindingJSONArray(
            buttons.binding,
            mergingIndexedUnknowns: preservedUnknownButtonBindings
        )
        if let rawBindings = OptionsCodec.RawJSONValue(foundationObject: mergedBindingsArray) {
            var rawButtonsDict = preservedButtonsExtraFields
            rawButtonsDict["binding"] = rawBindings
            let rawButtonsObject = OptionsCodec.RawJSONValue.object(rawButtonsDict)
            try container.encode(rawButtonsObject, forKey: .buttons)
        } else {
            try container.encode(buttons, forKey: .buttons)
        }
    }

    // Equatable
    static func == (a: Application, b: Application) -> Bool {
        return a.path == b.path
    }
}

/**
 * 工具函数
 */
extension Application {
    // 基本信息
    func getIcon() -> NSImage {
        return Utils.getApplicationIcon(fromPath: path)
    }
    func getName() -> String {
        if let name = displayName, name.count > 0 {
            return name
        }
        return Utils.getApplicationName(fromPath: path)
    }

    // MARK: - 滚动域解析

    /// 判断当前应用条目是否应应用 Mos 滚动处理 (处理白名单成员关系与 scrollMode == .disabled).
    func appliesScroll(allowlistEnabled: Bool) -> Bool {
        if allowlistEnabled && !includedInScrollAllowlist {
            return false
        }
        return scrollMode != .disabled
    }

    func getStep() -> Double {
        return scrollMode == .custom ? scroll.step : Options.shared.scroll.step
    }
    func getSpeed() -> Double {
        return scrollMode == .custom ? scroll.speed : Options.shared.scroll.speed
    }
    func getDuration() -> Double {
        return scrollMode == .custom ? scroll.durationTransition : Options.shared.scroll.durationTransition
    }

    // scrollMode == .inherit 时 resolvedScrollOptions() 为全局配置;
    // scrollMode == .custom 时完全使用应用自身配置, 不再受全局开关联动 (见 #1011);
    // scrollMode == .disabled 时全部返回 false (原生滚动透传).
    func isSmooth(_ block: Bool) -> Bool {
        if block || scrollMode == .disabled { return false }
        return resolvedScrollOptions().smooth
    }
    func isReverse() -> Bool {
        if scrollMode == .disabled { return false }
        return resolvedScrollOptions().reverse
    }
    func isReverseVertical() -> Bool {
        if scrollMode == .disabled { return false }
        let target = resolvedScrollOptions()
        return target.reverse && target.reverseVertical
    }
    func isReverseHorizontal() -> Bool {
        if scrollMode == .disabled { return false }
        let target = resolvedScrollOptions()
        return target.reverse && target.reverseHorizontal
    }
    func isSmoothVertical(_ block: Bool) -> Bool {
        if block || scrollMode == .disabled { return false }
        let target = resolvedScrollOptions()
        return target.smooth && target.smoothVertical
    }
    func isSmoothHorizontal(_ block: Bool) -> Bool {
        if block || scrollMode == .disabled { return false }
        let target = resolvedScrollOptions()
        return target.smooth && target.smoothHorizontal
    }

    // MARK: - 按键域解析

    func getButtonBindings() -> [ButtonBinding] {
        switch buttonMode {
        case .inherit:
            return Options.shared.buttons.binding
        case .custom:
            return buttons.binding
        case .disabled:
            return []
        }
    }
}

private extension Application {
    func resolvedScrollOptions() -> OPTIONS_SCROLL_DEFAULT {
        return scrollMode == .custom ? scroll : Options.shared.scroll
    }
}
