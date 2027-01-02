//
//  Options.swift
//  Mos
//  配置参数
//  Created by Caldis on 2018/2/19.
//  Copyright © 2018年 Caldis. All rights reserved.
//

import Cocoa
import ServiceManagement

struct OptionItem {
    struct General {
        static let OptionsExist = "optionsExist"
        static let SchemaVersion = "optionsSchemaVersion"
        static let HideStatusItem = "hideStatusItem"
    }

    struct Update {
        static let CheckOnAppStart = "updateCheckOnAppStart"
        static let IncludingBetaVersion = "updateIncludingBetaVersion"
    }

    struct Scroll {
        static let Smooth = "smooth"
        static let Reverse = "reverse"
        static let ReverseVertical = "reverseVertical"
        static let ReverseHorizontal = "reverseHorizontal"
        static let Dash = "dash"
        static let Toggle = "toggle"
        static let Block = "block"
        static let Step = "step"
        static let Speed = "speed"
        static let Duration = "duration"
        static let DeadZone = "deadZone"
        static let SmoothSimTrackpad = "smoothSimTrackpad"
        static let SmoothVertical = "smoothVertical"
        static let SmoothHorizontal = "smoothHorizontal"
        // Keep the key used by the earlier refresh-rate experiment.
        static let NormalizeTiming = "scrollFrameSync"
        static let TimeNormalization = "scrollTimeNormalization"
        static let ScreenFrameClock = "scrollScreenFrameClock"

        static func readNormalizeTiming(from defaults: UserDefaults) -> Bool {
            if let saved = defaults.object(forKey: NormalizeTiming) as? Bool { return saved }
            return defaults.bool(forKey: TimeNormalization) || defaults.bool(forKey: ScreenFrameClock)
        }
    }

    struct Button {
        static let Bindings = "buttonBindings"
    }

    struct Application {
        static let Allowlist = "allowlist"
        static let Applications = "applications"
        static let LegacyV1Backup = "applications_backup_v1"
    }
}

/// 配置分组: 变更通知与脏组写入的粒度
enum OptionsGroup: CaseIterable {
    case general, update, scroll, buttons, application, scenes
}

class Options {

    // 单例
    static let shared = Options()
    init() { NSLog("Module initialized: Options") }

    // 读取锁, 防止冲突
    private var readingOptionsLock = false

    // 常规
    var general = OPTIONS_GENERAL_DEFAULT() {
        didSet { markChanged(.general) }
    }
    // 更新
    var update = OPTIONS_UPDATE_DEFAULT() {
        didSet { markChanged(.update) }
    }
    // 滚动
    var scroll = OPTIONS_SCROLL_DEFAULT() {
        didSet { markChanged(.scroll) }
    }
    var scenes = ScrollSceneSettings() {
        didSet { if scenes != oldValue { markChanged(.scenes) } }
    }
    var scrollNormalizeTiming = false {
        didSet { if scrollNormalizeTiming != oldValue { markChanged(.scroll) } }
    }
    // 按钮绑定
    var buttons = OPTIONS_BUTTONS_DEFAULT() {
        didSet { markChanged(.buttons) }
    }
    // 应用
    var application = OPTIONS_APPLICATION_DEFAULT() {
        didSet { markChanged(.application) }
    }

    /// 保留无法 decode 的 binding 原始 JSON 元素 (来自未来 Mos 版本).
    /// 在 save 时按原索引合回去, 防止用户升级后再降级时丢失新版数据.
    fileprivate var preservedUnknownBindings: [PreservedUnknownItem] = []
    /// 保留无法 decode 的 Application 原始 JSON 元素 (防止单条损坏或未来版本数据清空整张应用表).
    fileprivate var preservedUnknownApplications: [Any] = []
    /// 迁移失败时禁止普通保存推进磁盘 schemaVersion, 避免下次启动跳过未完成的迁移步骤.
    fileprivate var suppressSchemaVersionAdvance = false
    /// 当磁盘原有 applications blob 外层损坏 (非 JSON 数组) 时开启写保护, 防止修改 allowlist 等同组字段覆写原始损坏数据.
    fileprivate var protectedCorruptApplicationsBlob = false
    /// 批量更新事务深度 (> 0 时暂存脏组, 事务结束时按组去重统一派发观察者).
    fileprivate var batchUpdateDepth = 0
    fileprivate var batchedDirtyGroups: Set<OptionsGroup> = []

    // 变更订阅 (append-only; 订阅者均为进程级单例, 无注销需求)
    fileprivate var observers: [(groups: Set<OptionsGroup>, handler: (OptionsGroup) -> Void)] = []
    // 待写入的脏组与调度标志
    fileprivate var pendingSaveGroups: Set<OptionsGroup> = []
    fileprivate var saveFlushScheduled = false
    #if DEBUG
    /// 测试钩子: flush 发生时回调脏组集合 (XCTest 下真实写入被跳过, 用它观测合并行为)
    var onFlushForTests: ((Set<OptionsGroup>) -> Void)?
    /// 测试钩子: 在读取锁内执行 body, 验证抑制语义
    func withReadingLockForTests(_ body: () -> Void) {
        readingOptionsLock = true
        defer { readingOptionsLock = false }
        body()
    }
    /// 测试/基准钩子: 以内存固定默认值覆盖滚动配置, 不读写宿主 UserDefaults
    func configureFixedDefaultsForTests(normalized: Bool, simTrackpad: Bool = false) {
        withReadingLockForTests {
            let defaults = OPTIONS_SCROLL_DEFAULT()
            defaults.smoothSimTrackpad = simTrackpad
            scroll = defaults
            scrollNormalizeTiming = normalized
            application = OPTIONS_APPLICATION_DEFAULT()
        }
    }
    #if MOS_SCROLL_BENCHMARK
    func configureBenchmark(normalized: Bool, simTrackpad: Bool = false) {
        configureFixedDefaultsForTests(normalized: normalized, simTrackpad: simTrackpad)
    }
    #endif
    #endif
}

/**
 * 变更订阅与脏组写入
 **/
extension Options {

    /// 订阅指定组的变更 (同步派发, 主线程)
    func observe(_ groups: Set<OptionsGroup>, handler: @escaping (OptionsGroup) -> Void) {
        observers.append((groups: groups, handler: handler))
    }

    /// 批量事务更新: 合并块内多次属性写入的观察者通知 (避免批量导入触发二次全量重编译).
    func performBatchUpdate(_ body: () -> Void) {
        assert(Thread.isMainThread, "Options.performBatchUpdate is main-thread-only")
        batchUpdateDepth += 1
        body()
        batchUpdateDepth -= 1
        guard batchUpdateDepth == 0, !readingOptionsLock, !batchedDirtyGroups.isEmpty else { return }
        let groups = batchedDirtyGroups
        batchedDirtyGroups.removeAll(keepingCapacity: true)
        for group in OptionsGroup.allCases where groups.contains(group) {
            for observer in observers where observer.groups.contains(group) {
                observer.handler(group)
            }
            pendingSaveGroups.insert(group)
        }
        scheduleSaveFlush()
    }

    /// 变更入口: 通知订阅者并调度该组的延迟写入 (同 tick 合并)
    func markChanged(_ group: OptionsGroup) {
        assert(Thread.isMainThread, "Options.markChanged is main-thread-only")
        // 读取期间 (readOptions) 抑制通知与保存
        guard !readingOptionsLock else { return }
        if batchUpdateDepth > 0 {
            batchedDirtyGroups.insert(group)
            return
        }
        for observer in observers where observer.groups.contains(group) {
            observer.handler(group)
        }
        pendingSaveGroups.insert(group)
        scheduleSaveFlush()
    }

    /// 身份路由: scroll 容器被全局配置与 per-app (Application.scroll) 复用
    func markChanged(scrollContainer: OPTIONS_SCROLL_DEFAULT) {
        markChanged(scrollContainer === scroll ? .scroll : .application)
    }
    /// 身份路由: buttons 容器被全局配置与 per-app (Application.buttons) 复用
    func markChanged(buttonsContainer: OPTIONS_BUTTONS_DEFAULT) {
        markChanged(buttonsContainer === buttons ? .buttons : .application)
    }

    private func scheduleSaveFlush() {
        guard !saveFlushScheduled else { return }
        saveFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingSaves()
        }
    }

    /// 写入所有脏组 (应用退出前由 AppDelegate 兜底调用)
    func flushPendingSaves() {
        saveFlushScheduled = false
        guard !pendingSaveGroups.isEmpty else { return }
        let groups = pendingSaveGroups
        pendingSaveGroups = []
        #if DEBUG
        onFlushForTests?(groups)
        #endif
        guard !AppRuntime.isRunningXCTest else { return }
        UserDefaults.standard.set("optionsExist", forKey: OptionItem.General.OptionsExist)
        if !suppressSchemaVersionAdvance {
            OptionsMigrator.writeCurrentVersionIfNotDowngrading(to: .standard)
        }
        for group in groups { save(group: group) }
    }
}

/**
 * 读取和写入
 **/
extension Options {
    
    // 从 UserDefaults 中读取到 currentOptions
    func readOptions() {
        // 配置项如果不存在则尝试用当前设置(默认设置)保存一次
        suppressSchemaVersionAdvance = false
        protectedCorruptApplicationsBlob = false
        if UserDefaults.standard.object(forKey: OptionItem.General.OptionsExist) == nil {
            saveOptions()
        } else if !AppRuntime.isRunningXCTest {
            // 启动期幂等顺序迁移 (v1 -> v2, 降级保护不覆写更高版本号)
            let migrationReport = OptionsMigrator.migrateIfNeeded(defaults: .standard)
            if migrationReport.failed {
                suppressSchemaVersionAdvance = true
            }
        }
        // 锁定
        readingOptionsLock = true
        // 按 schema 表逐条读入
        for entry in OptionsSchema.all { read(entry) }
        // Outside the schema: the read falls back to two legacy experiment keys.
        scrollNormalizeTiming = OptionItem.Scroll.readNormalizeTiming(from: .standard)
        ButtonUtils.shared.invalidateCache()
        // 解锁
        readingOptionsLock = false
    }

    // 按表读入单个条目 (各 case 语义与历史逐键读取一一对应)
    private func read(_ entry: OptionsSchema.Entry) {
        let defaults = UserDefaults.standard
        switch entry.storage {
        case let .loginItem(path):
            self[keyPath: path] = LoginServiceKit.isExistLoginItems(at: Bundle.main.bundlePath)
        case let .bool(key, whenMissing, path):
            self[keyPath: path] = defaults.object(forKey: key) == nil ? whenMissing : defaults.bool(forKey: key)
        case let .double(key, whenMissing, isValid, path):
            if let stored = defaults.object(forKey: key) as? Double, isValid(stored) {
                self[keyPath: path] = stored
            } else {
                self[keyPath: path] = whenMissing()
            }
        case let .hotkey(key, defaultValue, path):
            self[keyPath: path] = OptionsCodec.loadScrollHotkey(from: defaults, forKey: key, default: defaultValue())
        case .buttonBindings:
            buttons.binding = loadButtonsData()
        case .applications:
            application.applications = loadApplicationsData()
        }
    }
    
    // 同步写入全部配置 (首启播种与遗留路径; 常规变更走 markChanged 的脏组合并写入)
    func saveOptions() {
        guard !AppRuntime.isRunningXCTest else { return }

        if !readingOptionsLock {
            // 标识配置项存在并写入当前 schema 版本号 (若磁盘为未来高版本则保留不降写)
            UserDefaults.standard.set("optionsExist", forKey: OptionItem.General.OptionsExist)
            OptionsMigrator.writeCurrentVersionIfNotDowngrading(to: .standard)
            for group in OptionsGroup.allCases { save(group: group) }
        }
    }

    // 按组写入 UserDefaults (键与全量写入逐一对应, 零增减)
    private func save(group: OptionsGroup) {
        for entry in OptionsSchema.all where entry.group == group { write(entry) }
        if group == .scroll {
            UserDefaults.standard.set(scrollNormalizeTiming, forKey: OptionItem.Scroll.NormalizeTiming)
        }
    }

    // 按表写出单个条目
    private func write(_ entry: OptionsSchema.Entry) {
        let defaults = UserDefaults.standard
        switch entry.storage {
        case .loginItem:
            break // 状态源是系统登录项 (GeneralOptionsEffects 对账), 不写 UserDefaults
        case let .bool(key, _, path):
            defaults.set(self[keyPath: path], forKey: key)
        case let .double(key, _, _, path):
            defaults.set(self[keyPath: path], forKey: key)
        case let .hotkey(key, _, path):
            OptionsCodec.saveScrollHotkey(self[keyPath: path], to: defaults, forKey: key)
        case .buttonBindings:
            saveButtonBindingsData()
        case let .applications(key):
            if protectedCorruptApplicationsBlob {
                NSLog("Options: skipping save of applications blob because original stored blob failed outer JSON decode")
                return
            }
            do {
                let applicationsData = try OptionsCodec.encodeApplications(
                    application.applications.allElements,
                    mergingUnknowns: preservedUnknownApplications
                )
                defaults.set(applicationsData, forKey: key)
            } catch {
                NSLog("Failed to serialize applications data: \(error), skipping save")
            }
        }
    }

    // 安全加载按钮绑定数据
    private func loadButtonsData() -> [ButtonBinding] {
        let rawValue = UserDefaults.standard.object(forKey: OptionItem.Button.Bindings)
        guard let data = rawValue as? Data else {
            if rawValue != nil {
                NSLog("Button bindings data has wrong type: \(type(of: rawValue)), leaving untouched and using empty bindings")
            }
            preservedUnknownBindings = []
            return []
        }
        let result = OptionsCodec.decodeButtonBindingsWithIndexedUnknowns(from: data)
        preservedUnknownBindings = result.unknownItems
        return result.bindings
    }

    /// 容错解码 button binding 数组 (实现见 OptionsCodec, 此处保留既有调用面)
    static func decodeButtonBindingsWithUnknowns(
        from data: Data
    ) -> (bindings: [ButtonBinding], unknownElements: [Any]) {
        return OptionsCodec.decodeButtonBindingsWithUnknowns(from: data)
    }

    /// Convenience wrapper: 只返回已识别的 bindings (供单测和不关心 unknowns 的调用方).
    static func decodeButtonBindings(from data: Data) -> [ButtonBinding] {
        return OptionsCodec.decodeButtonBindingsWithUnknowns(from: data).bindings
    }

    /// 整体替换按钮绑定 (config import 用): 同时替换未知元素保留区, 保留原始索引位置保证仲裁声明顺序稳定
    func replaceButtonBindings(_ bindings: [ButtonBinding], preservedIndexedUnknowns: [PreservedUnknownItem]) {
        preservedUnknownBindings = preservedIndexedUnknowns
        buttons.binding = bindings
    }

    /// 整体替换按钮绑定兼容重载 (无显式索引时按尾部顺序保留)
    func replaceButtonBindings(_ bindings: [ButtonBinding], preservedUnknowns: [Any]) {
        preservedUnknownBindings = preservedUnknowns.enumerated().map { idx, element in
            PreservedUnknownItem(originalIndex: bindings.count + idx, rawJSON: element)
        }
        buttons.binding = bindings
    }

    /// 整体替换应用列表 (config import 用): 同时替换未知应用保留区并解除损坏 blob 写保护
    func replaceApplications(_ applications: [Application], preservedUnknowns: [Any]) {
        protectedCorruptApplicationsBlob = false
        preservedUnknownApplications = preservedUnknowns
        application.applications = EnhanceArray<Application>(
            withArray: applications,
            matchKey: "path",
            keyExtractor: { $0.path },
            uniqueKey: true,
            forObserver: { Options.shared.markChanged(.application) }
        )
    }

    // 保存按钮绑定数据 (按原相对顺序合并 preservedUnknownBindings, 不丢弃未来版本数据)
    private func saveButtonBindingsData() {
        do {
            let mergedData = try OptionsCodec.encodeButtonBindings(
                buttons.binding,
                mergingIndexedUnknowns: preservedUnknownBindings
            )
            UserDefaults.standard.set(mergedData, forKey: OptionItem.Button.Bindings)
        } catch {
            NSLog("Failed to encode button bindings data: \(error), skipping save")
        }
    }

    // 安全加载应用列表数据 (分层容错: 单条损坏/未来版本应用保留到 preservedUnknownApplications, 不清空合法应用)
    private func loadApplicationsData() -> EnhanceArray<Application> {
        let makeArray: ([Application]) -> EnhanceArray<Application> = { items in
            EnhanceArray<Application>(
                withArray: items,
                matchKey: "path",
                keyExtractor: { $0.path },
                uniqueKey: true,
                forObserver: { Options.shared.markChanged(.application) }
            )
        }

        let rawValue = UserDefaults.standard.object(forKey: OptionItem.Application.Applications)
        guard let data = rawValue as? Data else {
            if rawValue != nil {
                NSLog("Applications data has wrong type: \(type(of: rawValue)), leaving untouched and using empty list")
                protectedCorruptApplicationsBlob = true
            }
            preservedUnknownApplications = []
            return makeArray([])
        }

        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: data)
        if !decoded.wasOuterArrayValid {
            protectedCorruptApplicationsBlob = true
        }
        preservedUnknownApplications = decoded.unknownElements
        return makeArray(decoded.applications)
    }
}
