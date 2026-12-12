//
//  OptionsMigrator.swift
//  Mos
//  配置版本顺序迁移管线 (v1 -> v2 -> ...), 幂等安全, 支持降级保护与迁移前备份
//

import Foundation

enum OptionsMigrator {

    struct MigrationReport: Equatable {
        let fromVersion: Int
        let toVersion: Int
        let migrated: Bool
        let failed: Bool
        let backedUpLegacyApplications: Bool
        let deduplicatedPaths: [String]
        let preservedFutureVersion: Bool
    }

    /// 读取当前存储的配置版本号 (optionsExist 存在但缺失版本键视为 legacy v1).
    static func storedVersion(in defaults: UserDefaults) -> Int? {
        guard defaults.object(forKey: OptionItem.General.OptionsExist) != nil else {
            return nil
        }
        if let rawVersion = defaults.object(forKey: OptionItem.General.SchemaVersion) as? Int {
            return rawVersion
        }
        if let number = defaults.object(forKey: OptionItem.General.SchemaVersion) as? NSNumber {
            return number.intValue
        }
        return OptionsSchemaVersion.legacyV1
    }

    /// 写入当前版本号 (若磁盘上已是更高版本号, 保持原值不降写).
    static func writeCurrentVersionIfNotDowngrading(to defaults: UserDefaults) {
        if let existing = storedVersion(in: defaults), existing > OptionsSchemaVersion.current {
            return
        }
        defaults.set(OptionsSchemaVersion.current, forKey: OptionItem.General.SchemaVersion)
    }

    /// 顺序执行配置迁移 (幂等可重入).
    /// - 全新安装 (`optionsExist` 不存在): 不做迁移, 留给首启播种写入最新版本号
    /// - 未来版本 (`storedVersion > current`): 降级安全保护, 不改写版本号与配置
    /// - 旧版本 (`storedVersion < current`): 逐步升级并持久化
    @discardableResult
    static func migrateIfNeeded(defaults: UserDefaults) -> MigrationReport {
        guard let initialVersion = storedVersion(in: defaults) else {
            return MigrationReport(
                fromVersion: OptionsSchemaVersion.current,
                toVersion: OptionsSchemaVersion.current,
                migrated: false,
                failed: false,
                backedUpLegacyApplications: false,
                deduplicatedPaths: [],
                preservedFutureVersion: false
            )
        }

        if initialVersion > OptionsSchemaVersion.current {
            NSLog("OptionsMigrator: preserving newer schema version \(initialVersion) (current=\(OptionsSchemaVersion.current))")
            return MigrationReport(
                fromVersion: initialVersion,
                toVersion: initialVersion,
                migrated: false,
                failed: false,
                backedUpLegacyApplications: false,
                deduplicatedPaths: [],
                preservedFutureVersion: true
            )
        }

        if initialVersion == OptionsSchemaVersion.current {
            return MigrationReport(
                fromVersion: initialVersion,
                toVersion: initialVersion,
                migrated: false,
                failed: false,
                backedUpLegacyApplications: false,
                deduplicatedPaths: [],
                preservedFutureVersion: false
            )
        }

        var workingVersion = initialVersion
        var backedUpLegacy = false
        var dedupPaths: [String] = []

        if workingVersion < 2 {
            let v1Result = migrateV1ToV2(defaults: defaults)
            guard v1Result.succeeded else {
                // 失败时不推进版本号, 不删除用户原数据
                return MigrationReport(
                    fromVersion: initialVersion,
                    toVersion: workingVersion,
                    migrated: false,
                    failed: true,
                    backedUpLegacyApplications: v1Result.backedUp,
                    deduplicatedPaths: [],
                    preservedFutureVersion: false
                )
            }
            backedUpLegacy = v1Result.backedUp
            dedupPaths = v1Result.deduplicatedPaths
            workingVersion = 2
            defaults.set(workingVersion, forKey: OptionItem.General.SchemaVersion)
        }

        return MigrationReport(
            fromVersion: initialVersion,
            toVersion: workingVersion,
            migrated: workingVersion != initialVersion,
            failed: false,
            backedUpLegacyApplications: backedUpLegacy,
            deduplicatedPaths: dedupPaths,
            preservedFutureVersion: false
        )
    }

    /// 纯内存迁移单份 applications JSON blob (v1 -> v2, 含去重与未知条目保留).
    static func migrateApplicationsData(
        _ rawData: Data
    ) -> (applications: [Application], unknownElements: [Any], deduplicatedPaths: [String], encodedData: Data?) {
        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: rawData)
        guard decoded.wasOuterArrayValid else {
            return (applications: [], unknownElements: [], deduplicatedPaths: [], encodedData: nil)
        }
        let encoded = try? OptionsCodec.encodeApplications(
            decoded.applications,
            mergingUnknowns: decoded.unknownElements
        )
        return (
            applications: decoded.applications,
            unknownElements: decoded.unknownElements,
            deduplicatedPaths: decoded.deduplicatedPaths,
            encodedData: encoded
        )
    }

    // MARK: - Step v1 -> v2

    private static func migrateV1ToV2(
        defaults: UserDefaults
    ) -> (succeeded: Bool, backedUp: Bool, deduplicatedPaths: [String]) {
        guard let rawValue = defaults.object(forKey: OptionItem.Application.Applications) else {
            // 无旧 applications 数据也直接升级版本号
            return (succeeded: true, backedUp: false, deduplicatedPaths: [])
        }
        guard let rawData = rawValue as? Data else {
            // 类型非 Data: 保留原值不盲目删库, 但允许版本号推进避免每次重跑
            NSLog("OptionsMigrator: applications value is not Data during v1->v2 migration, leaving untouched")
            return (succeeded: true, backedUp: false, deduplicatedPaths: [])
        }

        var backedUp = false
        if defaults.object(forKey: OptionItem.Application.LegacyV1Backup) == nil {
            defaults.set(rawData, forKey: OptionItem.Application.LegacyV1Backup)
            backedUp = true
        }

        let decoded = OptionsCodec.decodeApplicationsWithUnknowns(from: rawData)
        guard decoded.wasOuterArrayValid else {
            NSLog("OptionsMigrator: applications blob is not a JSON array, preserving raw blob and backup")
            return (succeeded: false, backedUp: backedUp, deduplicatedPaths: [])
        }

        if !decoded.deduplicatedPaths.isEmpty {
            NSLog("OptionsMigrator: deduplicated \(decoded.deduplicatedPaths.count) duplicate application path(s): \(decoded.deduplicatedPaths.joined(separator: ", "))")
        }

        do {
            let upgradedData = try OptionsCodec.encodeApplications(
                decoded.applications,
                mergingUnknowns: decoded.unknownElements
            )
            defaults.set(upgradedData, forKey: OptionItem.Application.Applications)
            return (succeeded: true, backedUp: backedUp, deduplicatedPaths: decoded.deduplicatedPaths)
        } catch {
            NSLog("OptionsMigrator: failed to encode upgraded v2 applications: \(error)")
            return (succeeded: false, backedUp: backedUp, deduplicatedPaths: [])
        }
    }
}
