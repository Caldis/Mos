//
//  GeneralOptionsEffects.swift
//  Mos
//  常规设置的系统副作用: 订阅 .general 组变更, 幂等对账登录项与状态栏图标
//  (副作用从 OPTIONS_GENERAL_DEFAULT 的 willSet 外移, 令容器成为纯数据)
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa
import LoginServiceKit

enum GeneralOptionsEffects {

    // 注册订阅 (app 启动路径调用一次)
    static func installOptionsObservers() {
        Options.shared.observe([.general]) { _ in
            applyAll()
        }
    }

    // 幂等对账: 以 Options 内存态为准同步系统状态
    // readOptions 期间变更通知被抑制, 启动时需在 readOptions 后手动调用一次
    static func applyAll() {
        // 状态栏图标可见性
        if Options.shared.general.hideStatusItem {
            StatusItemManager.hideStatusItem()
        } else {
            StatusItemManager.showStatusItem()
        }
        // 登录项 (仅状态不一致时写入, 防循环)
        let expectAutoLaunch = Options.shared.general.autoLaunch
        if LoginServiceKit.isExistLoginItems(at: Bundle.main.bundlePath) != expectAutoLaunch {
            Utils.launchAtStartup(on: expectAutoLaunch)
        }
    }
}
