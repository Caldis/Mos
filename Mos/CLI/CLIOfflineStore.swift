//
//  CLIOfflineStore.swift
//  Mos
//  CLI 离线模式存储: app 未运行时直写 UserDefaults 域 (下次启动生效).
//  绝不实例化 Options.shared 或触碰 UI; 编解码复用 OptionsCodec.
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

struct CLIOfflineStore {

    let defaults: UserDefaults
    let domain: String

    /// 解析真实所属的 .app Bundle (经 /usr/local/bin/mos 软链调用时 Bundle.main 会指向 /usr/local/bin,
    /// 读不到 Info.plist 与资源, 需沿可执行文件真实路径回溯到外层 .app).
    static let resolvedAppBundle: Bundle = {
        let rawPath = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        if !rawPath.isEmpty {
            let realExecutable = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
            let appURL = realExecutable
                .deletingLastPathComponent() // MacOS
                .deletingLastPathComponent() // Contents
                .deletingLastPathComponent() // *.app
            if appURL.pathExtension == "app", let bundle = Bundle(url: appURL) {
                return bundle
            }
        }
        return Bundle.main
    }()

    /// 配置域: 优先取真实 .app Bundle 的 CFBundleIdentifier (兼容本地 MosDebug.local.xcconfig 覆写),
    /// 仅在非 bundle 环境下回落编译期默认值.
    static let compiledDomain: String = {
        if let bundleID = resolvedAppBundle.bundleIdentifier, !bundleID.isEmpty {
            return bundleID
        }
        #if DEBUG
        return "com.caldis.Mos.debug"
        #else
        return "com.caldis.Mos"
        #endif
    }()

    /// CLI 端口名 (与 CLIRemoteServer 保持一致)
    static let portName = compiledDomain + ".cli"

    static func resolve() -> CLIOfflineStore? {
        // 正常路径: 以 app 二进制身份运行, standard 即目标域
        if Bundle.main.bundleIdentifier == compiledDomain {
            return CLIOfflineStore(defaults: .standard, domain: compiledDomain)
        }
        // 兜底: Bundle 解析异常时显式指定域 (suiteName 不得等于自身 bundle id, 上面已排除)
        guard let suite = UserDefaults(suiteName: compiledDomain) else { return nil }
        return CLIOfflineStore(defaults: suite, domain: compiledDomain)
    }

    /// 配置域是否已播种 (GUI 首启或 CLI 播种过)
    var isSeeded: Bool {
        return defaults.object(forKey: OptionItem.General.OptionsExist) != nil
    }

    /// 若已播种则先执行幂等迁移 (确保离线 CLI 在修改 v1 配置前先写入 applications_backup_v1 并完成升级).
    @discardableResult
    func ensureMigratedIfSeeded() -> OptionsMigrator.MigrationReport? {
        guard isSeeded else { return nil }
        return OptionsMigrator.migrateIfNeeded(defaults: defaults)
    }

    /// 全新域播种: 等价 GUI 首启 saveOptions() 的输出 (fresh 容器默认值 + sentinel).
    /// 必须先播种再写增量, 否则 app 首启的 saveOptions() 会用默认值覆盖 CLI 写入.
    func seedIfNeeded() {
        if isSeeded {
            _ = ensureMigratedIfSeeded()
            return
        }
        let fresh = Options()
        for entry in OptionsSchema.all {
            switch entry.storage {
            case .loginItem:
                break
            case let .bool(key, _, path):
                defaults.set(fresh[keyPath: path], forKey: key)
            case let .double(key, _, _, path):
                defaults.set(fresh[keyPath: path], forKey: key)
            case let .hotkey(key, _, path):
                OptionsCodec.saveScrollHotkey(fresh[keyPath: path], to: defaults, forKey: key)
            case let .buttonBindings(key):
                if let data = try? OptionsCodec.encodeButtonBindings([], mergingUnknowns: []) {
                    defaults.set(data, forKey: key)
                }
            case let .applications(key):
                if let data = fresh.application.applications.json() {
                    defaults.set(data, forKey: key)
                }
            }
        }
        defaults.set("optionsExist", forKey: OptionItem.General.OptionsExist)
        OptionsMigrator.writeCurrentVersionIfNotDowngrading(to: defaults)
    }

    // MARK: - 单键读写

    /// 读取设置的 JSON 兼容值 (语义与 Options.read(entry:) 一一对应; nullable 的缺失值 → NSNull)
    func readValue(for setting: CLISetting) -> Any {
        guard let storage = setting.storage else { return NSNull() }
        switch storage {
        case let .loginItem(_):
            return LoginServiceKit.isExistLoginItems(at: Bundle.main.bundlePath)
        case let .bool(key, whenMissing, _):
            return defaults.object(forKey: key) == nil ? whenMissing : defaults.bool(forKey: key)
        case let .double(key, whenMissing, isValid, _):
            if let stored = defaults.object(forKey: key) as? Double, isValid(stored) {
                return stored
            }
            return whenMissing()
        case let .hotkey(key, defaultValue, _):
            guard let hotkey = OptionsCodec.loadScrollHotkey(from: defaults, forKey: key, default: defaultValue()),
                  let canonical = CLIOptionRegistry.canonicalJSON(of: hotkey) else {
                return NSNull()
            }
            return canonical
        case let .buttonBindings(key):
            // 仅展示可识别的 bindings (未知元素在写回时保留, 但不作为可编辑面暴露)
            guard let data = defaults.object(forKey: key) as? Data else { return [Any]() }
            let bindings = OptionsCodec.decodeButtonBindingsWithUnknowns(from: data).bindings
            guard let encoded = try? OptionsCodec.encodeButtonBindings(bindings, mergingUnknowns: []),
                  let array = try? JSONSerialization.jsonObject(with: encoded) else {
                return [Any]()
            }
            return array
        case .applications:
            return NSNull() // collection: 经 app 命令族读取
        }
    }

    /// 写入已规范化的值 (调用方已通过 CLIOptionRegistry.validate)
    /// 返回错误描述, nil 表示成功
    func writeValue(_ canonical: Any, for setting: CLISetting) -> String? {
        guard let storage = setting.storage else {
            return "\(setting.keyPath): not writable at global scope"
        }
        switch storage {
        case .loginItem:
            guard let flag = canonical as? Bool else { return "\(setting.keyPath): internal type mismatch" }
            Utils.launchAtStartup(on: flag)
            return nil
        case let .bool(key, _, _):
            guard let flag = canonical as? Bool else { return "\(setting.keyPath): internal type mismatch" }
            defaults.set(flag, forKey: key)
            return nil
        case let .double(key, _, _, _):
            guard let number = canonical as? Double else { return "\(setting.keyPath): internal type mismatch" }
            defaults.set(number, forKey: key)
            return nil
        case let .hotkey(key, _, _):
            if canonical is NSNull {
                OptionsCodec.saveScrollHotkey(nil, to: defaults, forKey: key)
                return nil
            }
            guard let object = canonical as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let hotkey = try? JSONDecoder().decode(ScrollHotkey.self, from: data) else {
                return "\(setting.keyPath): internal hotkey mismatch"
            }
            OptionsCodec.saveScrollHotkey(hotkey, to: defaults, forKey: key)
            return nil
        case let .buttonBindings(key):
            guard let array = canonical as? [Any],
                  let inputData = try? JSONSerialization.data(withJSONObject: array),
                  case let decoded = OptionsCodec.decodeButtonBindingsWithUnknowns(from: inputData).bindings else {
                return "\(setting.keyPath): internal bindings mismatch"
            }
            // 按原相对索引保留既有 blob 中的未知元素 (未来版本数据), 与 app 内 save 行为一致
            let existingUnknowns: [PreservedUnknownItem]
            if let existingData = defaults.object(forKey: key) as? Data {
                existingUnknowns = OptionsCodec.decodeButtonBindingsWithIndexedUnknowns(from: existingData).unknownItems
            } else {
                existingUnknowns = []
            }
            guard let merged = try? OptionsCodec.encodeButtonBindings(decoded, mergingIndexedUnknowns: existingUnknowns) else {
                return "\(setting.keyPath): failed to encode bindings"
            }
            defaults.set(merged, forKey: key)
            return nil
        case .applications:
            return "\(setting.keyPath): use 'mos app' commands"
        }
    }

    // MARK: - 例外应用 blob (raw JSON 形态)

    /// 读取 applications 数组 (仅用于只读列表展示; 跳过无法解码的非字典未知元素)
    func readApplicationsArray() -> [[String: Any]] {
        guard let data = defaults.object(forKey: OptionItem.Application.Applications) as? Data else {
            return []
        }
        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: data)
        guard decoded.wasOuterArrayValid else { return [] }
        return decoded.applications.compactMap { CLIAppEntryEditor.encodeEntry($0) }
    }

    enum ApplicationsMutationReadResult {
        case success([[String: Any]])
        case failure(String)
    }

    /// 离线写操作前读取可安全修改的 applications 数组:
    /// 1. 若已播种先执行 v1->v2 迁移 (创建 applications_backup_v1 备份);
    /// 2. 若外层存储 blob 损坏 (非 JSON 数组) 或迁移失败, 返回错误中止写入, 绝不静默清空既有配置.
    func readApplicationsForMutation() -> ApplicationsMutationReadResult {
        if let report = ensureMigratedIfSeeded(), report.failed {
            return .failure("applications: stored data failed migration; refusing to overwrite corrupted data")
        }
        guard let rawValue = defaults.object(forKey: OptionItem.Application.Applications) else {
            return .success([])
        }
        guard let data = rawValue as? Data else {
            return .failure("applications: stored value is not binary JSON data; refusing to overwrite")
        }
        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: data)
        guard decoded.wasOuterArrayValid else {
            return .failure("applications: stored JSON is corrupted (expected array); refusing to overwrite")
        }
        return .success(decoded.applications.compactMap { CLIAppEntryEditor.encodeEntry($0) })
    }

    /// 写入 applications 数组. 写前校验每个元素可解码为非空 path 的 Application,
    /// 同时保留磁盘上既有的未知未来版本应用条目 (避免离线 CLI 覆盖未来版本数据).
    /// 返回错误描述, nil 表示成功
    func writeApplicationsArray(_ array: [[String: Any]]) -> String? {
        guard JSONSerialization.isValidJSONObject(array),
              let data = try? JSONSerialization.data(withJSONObject: array) else {
            return "applications: failed to encode entries"
        }
        guard let decoded = try? JSONDecoder().decode([Application].self, from: data),
              !decoded.contains(where: { $0.path.isEmpty }) else {
            return "applications: the resulting list would be rejected by Mos, nothing written"
        }
        let dedup = OptionsCodec.deduplicateApplications(decoded).applications
        let existingUnknowns: [Any]
        if let existingData = defaults.object(forKey: OptionItem.Application.Applications) as? Data {
            existingUnknowns = OptionsCodec.decodeApplicationsWithUnknowns(from: existingData).unknownElements
        } else {
            existingUnknowns = []
        }
        guard let encoded = try? OptionsCodec.encodeApplications(dedup, mergingUnknowns: existingUnknowns) else {
            return "applications: failed to encode deduplicated entries"
        }
        defaults.set(encoded, forKey: OptionItem.Application.Applications)
        return nil
    }

    /// 写入 button bindings 原始数组 (config import 用: 文档数组逐字落盘, 含未来版本的未知元素)
    func writeRawButtonBindings(_ array: [Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(array),
              let data = try? JSONSerialization.data(withJSONObject: array) else {
            return "buttons.binding: failed to encode bindings"
        }
        defaults.set(data, forKey: OptionItem.Button.Bindings)
        return nil
    }
}
