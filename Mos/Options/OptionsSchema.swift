//
//  OptionsSchema.swift
//  Mos
//  设置持久化 schema: 单一信源描述表, readOptions/save 按表驱动 (CLI registry 亦消费此表)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

enum OptionsSchema {

    /// 存储绑定: UserDefaults 键 ↔ 容器属性的读写方式
    /// whenMissing/defaultValue 用闭包取自 fresh 容器, 避免默认值出现第二份定义
    enum Storage {
        /// 普通 Bool (whenMissing 保持各键历史语义: 早期键缺失视为 false, 后加键缺失回退默认)
        case bool(key: String, whenMissing: Bool, path: ReferenceWritableKeyPath<Options, Bool>)
        /// 普通 Double (缺失或非法值回退容器默认)
        case double(key: String, whenMissing: () -> Double, isValid: (Double) -> Bool, path: ReferenceWritableKeyPath<Options, Double>)
        /// 滚动热键 (Data JSON; 旧版 Int 自动迁移; 配置已存在但键缺失表示用户主动清除 → nil)
        case hotkey(key: String, defaultValue: () -> ScrollHotkey?, path: ReferenceWritableKeyPath<Options, ScrollHotkey?>)
        /// 按钮绑定 blob (容错解码, 未知元素经 preservedUnknownBindings 往返保留)
        case buttonBindings(key: String)
        /// 例外应用 blob (EnhanceArray 重建)
        case applications(key: String)
        /// 登录项 (状态源是系统登录项, 不写 UserDefaults)
        case loginItem(path: ReferenceWritableKeyPath<Options, Bool>)
    }

    struct Entry {
        let group: OptionsGroup
        /// 容器 stored property 名 (CLI key-path 的第二段; 覆盖测试与 Mirror label 对账)
        let name: String
        let storage: Storage
    }

    /// 全部持久化条目, 按组内读写顺序排列 (与历史 readOptions/save 逐键一致)
    static let all: [Entry] = [
        // 常规
        Entry(group: .general, name: "autoLaunch", storage: .loginItem(path: \Options.general.autoLaunch)),
        Entry(group: .general, name: "hideStatusItem", storage: .bool(key: OptionItem.General.HideStatusItem, whenMissing: false, path: \Options.general.hideStatusItem)),
        // 更新
        Entry(group: .update, name: "checkOnAppStart", storage: .bool(key: OptionItem.Update.CheckOnAppStart, whenMissing: false, path: \Options.update.checkOnAppStart)),
        Entry(group: .update, name: "includingBetaVersion", storage: .bool(key: OptionItem.Update.IncludingBetaVersion, whenMissing: false, path: \Options.update.includingBetaVersion)),
        // 滚动
        Entry(group: .scroll, name: "smooth", storage: .bool(key: OptionItem.Scroll.Smooth, whenMissing: false, path: \Options.scroll.smooth)),
        Entry(group: .scroll, name: "reverse", storage: .bool(key: OptionItem.Scroll.Reverse, whenMissing: false, path: \Options.scroll.reverse)),
        Entry(group: .scroll, name: "reverseVertical", storage: .bool(key: OptionItem.Scroll.ReverseVertical, whenMissing: true, path: \Options.scroll.reverseVertical)),
        Entry(group: .scroll, name: "reverseHorizontal", storage: .bool(key: OptionItem.Scroll.ReverseHorizontal, whenMissing: true, path: \Options.scroll.reverseHorizontal)),
        Entry(group: .scroll, name: "dash", storage: .hotkey(key: OptionItem.Scroll.Dash, defaultValue: { OPTIONS_SCROLL_DEFAULT().dash }, path: \Options.scroll.dash)),
        Entry(group: .scroll, name: "toggle", storage: .hotkey(key: OptionItem.Scroll.Toggle, defaultValue: { OPTIONS_SCROLL_DEFAULT().toggle }, path: \Options.scroll.toggle)),
        Entry(group: .scroll, name: "block", storage: .hotkey(key: OptionItem.Scroll.Block, defaultValue: { OPTIONS_SCROLL_DEFAULT().block }, path: \Options.scroll.block)),
        Entry(group: .scroll, name: "step", storage: .double(key: OptionItem.Scroll.Step, whenMissing: { OPTIONS_SCROLL_DEFAULT().step }, isValid: { $0.isFinite && $0 > 0 }, path: \Options.scroll.step)),
        Entry(group: .scroll, name: "speed", storage: .double(key: OptionItem.Scroll.Speed, whenMissing: { OPTIONS_SCROLL_DEFAULT().speed }, isValid: { $0.isFinite && $0 > 0 }, path: \Options.scroll.speed)),
        Entry(group: .scroll, name: "duration", storage: .double(key: OptionItem.Scroll.Duration, whenMissing: { OPTIONS_SCROLL_DEFAULT().duration }, isValid: { $0.isFinite && $0 > 0 }, path: \Options.scroll.duration)),
        Entry(group: .scroll, name: "deadZone", storage: .double(key: OptionItem.Scroll.DeadZone, whenMissing: { OPTIONS_SCROLL_DEFAULT().deadZone }, isValid: { $0.isFinite && $0 >= 0 }, path: \Options.scroll.deadZone)),
        Entry(group: .scroll, name: "smoothSimTrackpad", storage: .bool(key: OptionItem.Scroll.SmoothSimTrackpad, whenMissing: false, path: \Options.scroll.smoothSimTrackpad)),
        Entry(group: .scroll, name: "smoothVertical", storage: .bool(key: OptionItem.Scroll.SmoothVertical, whenMissing: true, path: \Options.scroll.smoothVertical)),
        Entry(group: .scroll, name: "smoothHorizontal", storage: .bool(key: OptionItem.Scroll.SmoothHorizontal, whenMissing: true, path: \Options.scroll.smoothHorizontal)),
        // 按钮绑定
        Entry(group: .buttons, name: "debounceMs", storage: .double(
            key: OptionItem.Button.DebounceMs, whenMissing: { OPTIONS_BUTTONS_DEFAULT().debounceMs },
            isValid: { OPTIONS_BUTTONS_DEFAULT.debounceRange.contains($0) }, path: \Options.buttons.debounceMs)),
        Entry(group: .buttons, name: "binding", storage: .buttonBindings(key: OptionItem.Button.Bindings)),
        // 应用
        Entry(group: .application, name: "allowlist", storage: .bool(key: OptionItem.Application.Allowlist, whenMissing: false, path: \Options.application.allowlist)),
        Entry(group: .application, name: "applications", storage: .applications(key: OptionItem.Application.Applications)),
    ]
}
