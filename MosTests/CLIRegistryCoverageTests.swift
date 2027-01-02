import XCTest
@testable import Mos_Debug

/// CLI 同构守门测试 (一致性机制的核心).
///
/// 覆盖域定义: "交互设置" = 各 OPTIONS_*_DEFAULT 容器与 Application 的 stored property.
/// 任何新增设置若未同步提供 CLI 同构接口, 本测试红灯并给出处方式修复指引.
///
/// 不在覆盖域内的持久化键 (设计如此, 记录在案):
/// - `optionsExist` 哨兵键: 播种逻辑所有, 非容器属性
/// - Logi 调试/隐藏键 (LogiBLEStandard* 等): 非容器属性, 开发者面
/// - 透传类型内部字段 (ScrollHotkey/ButtonBinding/OpenTargetPayload):
///   CLI 复用 app 自身 Codable 路径, 新字段与 GUI 持久化同步流动, 无需逐字段登记
final class CLIRegistryCoverageTests: XCTestCase {

    private static let fixInstruction = """
    To fix: (1) add an OptionsSchema entry (storage binding) and CLI metadata in \
    Mos/CLI/CLIOptionRegistry.swift — help and schema output are generated from it; \
    (2) add a round-trip case in MosTests/CLIRegistryRoundTripTests.swift; \
    (3) ONLY if the setting is intentionally GUI-only, add it to \
    CLIOptionRegistry.coverageExemptions with a written reason. \
    See .agents/docs/quality-gates.md ("CLI 同构").
    """

    private func isCovered(_ keyPath: String) -> Bool {
        if CLIOptionRegistry.globalSetting(named: keyPath) != nil { return true }
        if CLIOptionRegistry.appSetting(named: keyPath) != nil { return true }
        if CLIOptionRegistry.collectionKeyPaths.contains(keyPath) { return true }
        if CLIOptionRegistry.coverageExemptions.contains(where: { $0.keyPath == keyPath && !$0.reason.isEmpty }) { return true }
        return false
    }

    /// 正扫: 每个容器 stored property 必须被 CLI registry 覆盖 (或带理由豁免)
    func testEveryContainerPropertyIsCLIAddressable() {
        for id in ScrollSceneID.allCases {
            XCTAssertNotNil(CLIOptionRegistry.globalSetting(named: id.preferenceKey))
            XCTAssertNil(CLIOptionRegistry.appSetting(named: id.preferenceKey))
        }
        let containers: [(Any, String)] = [
            (OPTIONS_GENERAL_DEFAULT(), "general"),
            (OPTIONS_UPDATE_DEFAULT(), "update"),
            (OPTIONS_SCROLL_DEFAULT(), "scroll"),
            (OPTIONS_BUTTONS_DEFAULT(), "buttons"),
            (OPTIONS_APPLICATION_DEFAULT(), "application"),
        ]
        for (container, group) in containers {
            for child in Mirror(reflecting: container).children {
                guard let label = child.label else { continue }
                let keyPath = "\(group).\(label)"
                XCTAssertTrue(
                    isCovered(keyPath),
                    "CLI coverage gap: \(type(of: container)).\(label) (key-path \"\(keyPath)\") has no CLIOptionRegistry entry. Every interactive Mos setting must be scriptable via the mos CLI. \(Self.fixInstruction)"
                )
            }
        }
    }

    /// 正扫: Application (per-app 例外) 的每个 stored property 必须有 app 作用域寻址
    func testEveryApplicationPropertyIsCLIAddressable() {
        for child in Mirror(reflecting: Application(path: "/x")).children {
            guard let label = child.label else { continue }
            switch label {
            case "path", "schemaVersion", "preservedUnknownButtonBindings", "preservedExtraFields", "preservedButtonsExtraFields":
                continue // 身份键、持久化版本号与未来版本未知字段保留区, 非交互式 CLI 设置
            case "scroll":
                // 递归: scroll 容器的每个字段都必须可经 "scroll.<name>" 在 app 作用域寻址
                for scrollChild in Mirror(reflecting: OPTIONS_SCROLL_DEFAULT()).children {
                    guard let scrollLabel = scrollChild.label else { continue }
                    let keyPath = "scroll.\(scrollLabel)"
                    XCTAssertNotNil(
                        CLIOptionRegistry.appSetting(named: keyPath),
                        "CLI coverage gap: per-app scroll field \"\(keyPath)\" is not addressable via 'mos app set'. \(Self.fixInstruction)"
                    )
                }
            case "buttons":
                XCTAssertNotNil(
                    CLIOptionRegistry.appSetting(named: "buttons.binding"),
                    "CLI coverage gap: per-app buttons override is not addressable via 'mos app set'. \(Self.fixInstruction)"
                )
            default:
                XCTAssertNotNil(
                    CLIOptionRegistry.appSetting(named: label),
                    "CLI coverage gap: Application.\(label) is not addressable via 'mos app set'. \(Self.fixInstruction)"
                )
            }
        }
    }

    /// 反扫: registry 条目必须对应真实的容器属性 (防改名/删除后残留幽灵条目)
    func testEveryRegistryEntryMapsToARealProperty() {
        var realKeyPaths = Set(ScrollSceneID.allCases.map(\.preferenceKey))
        let containers: [(Any, String)] = [
            (OPTIONS_GENERAL_DEFAULT(), "general"),
            (OPTIONS_UPDATE_DEFAULT(), "update"),
            (OPTIONS_SCROLL_DEFAULT(), "scroll"),
            (OPTIONS_BUTTONS_DEFAULT(), "buttons"),
            (OPTIONS_APPLICATION_DEFAULT(), "application"),
        ]
        for (container, group) in containers {
            for child in Mirror(reflecting: container).children where child.label != nil {
                realKeyPaths.insert("\(group).\(child.label!)")
            }
        }
        for setting in CLIOptionRegistry.globalSettings {
            XCTAssertTrue(
                realKeyPaths.contains(setting.keyPath),
                "Ghost registry entry: \"\(setting.keyPath)\" does not match any container stored property. Rename or remove the entry (and its OptionsSchema row)."
            )
        }
        // per-app-only 条目对照 Application/scroll 的真实属性
        var appFieldNames: Set<String> = []
        for child in Mirror(reflecting: Application(path: "/x")).children where child.label != nil {
            appFieldNames.insert(child.label!)
        }
        for setting in CLIOptionRegistry.perAppOnlySettings {
            let root = setting.keyPath.split(separator: ".").first.map(String.init) ?? setting.keyPath
            XCTAssertTrue(
                appFieldNames.contains(root),
                "Ghost per-app registry entry: \"\(setting.keyPath)\" does not match any Application stored property."
            )
            if setting.keyPath.hasPrefix("scroll.") {
                let field = String(setting.keyPath.dropFirst("scroll.".count))
                let scrollFields = Set(Mirror(reflecting: OPTIONS_SCROLL_DEFAULT()).children.compactMap { $0.label })
                XCTAssertTrue(
                    scrollFields.contains(field),
                    "Ghost per-app registry entry: \"\(setting.keyPath)\" does not match any scroll container property."
                )
            }
        }
        // metadata 表不得含未被派生使用的幽灵键
        XCTAssertEqual(
            CLIOptionRegistry.metadataKeyPaths,
            Set(CLIOptionRegistry.globalSettings.map { $0.keyPath }),
            "CLIOptionRegistry.metadata holds keys that no OptionsSchema entry derives (or an entry failed to derive because metadata is missing)."
        )
    }

    /// help/schema 完整性: 生成产物必须包含每个 keyPath (生成式的双保险)
    func testHelpAndSchemaContainEveryKeyPath() {
        let settingsText = CLIHelp.settingsText()
        for setting in CLIOptionRegistry.globalSettings + CLIOptionRegistry.perAppOnlySettings {
            XCTAssertTrue(
                settingsText.contains(setting.keyPath),
                "'mos help settings' output is missing \"\(setting.keyPath)\" — help must be generated from the registry."
            )
            XCTAssertFalse(setting.help.isEmpty, "registry entry \"\(setting.keyPath)\" has empty help text")
        }
    }

    /// 命令面完整性: 分发表 / help 目录 / 详细帮助三者一一对应
    func testCommandSurfaceIsConsistent() {
        let catalogNames = Set(CLIHelp.commandCatalog.map { $0.name })
        XCTAssertEqual(
            catalogNames, CLIMain.knownCommands,
            "CLIHelp.commandCatalog and CLIMain.knownCommands diverged — a command exists without help, or help lists a command that cannot be dispatched."
        )
        XCTAssertEqual(
            Set(CLIHelp.commandDetails.keys), CLIMain.knownCommands,
            "Every command needs a 'mos help <command>' entry in CLIHelp.commandDetails."
        )
    }

    /// 豁免表契约: 理由不得为空
    func testExemptionsCarryReasons() {
        for exemption in CLIOptionRegistry.coverageExemptions {
            XCTAssertFalse(
                exemption.reason.isEmpty,
                "coverageExemptions entry \"\(exemption.keyPath)\" has an empty reason — exemptions must explain why the setting is intentionally GUI-only."
            )
        }
    }

    private func isGlobalSettingCovered(_ keyPath: String) -> Bool {
        if CLIOptionRegistry.globalSetting(named: keyPath) != nil { return true }
        if CLIOptionRegistry.collectionKeyPaths.contains(keyPath) { return true }
        if CLIOptionRegistry.coverageExemptions.contains(where: { $0.keyPath == keyPath && !$0.reason.isEmpty }) { return true }
        return false
    }

    /// 根容器与顶层属性对账: 防止新增 OptionsGroup 分组 (如 gestures/autoScroll) 或 Options 顶层持久化字段绕过 5 容器枚举
    func testOptionsRootPropertiesAndGroupsAreAccountedFor() {
        let expectedGroups: Set<OptionsGroup> = [.general, .update, .scroll, .buttons, .application, .scenes]
        XCTAssertEqual(
            Set(OptionsGroup.allCases),
            expectedGroups,
            "A new OptionsGroup was added without updating CLIRegistryCoverageTests container reflection and CLIOptionRegistry. \(Self.fixInstruction)"
        )

        let knownContainerFields: Set<String> = ["general", "update", "scroll", "buttons", "application", "scenes"]
        let knownInternalRuntimeFields: Set<String> = [
            "readingOptionsLock",
            "preservedUnknownBindings",
            "preservedUnknownApplications",
            "suppressSchemaVersionAdvance",
            "protectedCorruptApplicationsBlob",
            "batchUpdateDepth",
            "batchedDirtyGroups",
            "observers",
            "pendingSaveGroups",
            "saveFlushScheduled",
            "onFlushForTests",
        ]
        // 顶层持久化实验性设置的显式带理由豁免 (不得静默归入内部运行时字段)
        let explicitRootPreferenceExemptions: [(field: String, reason: String)] = [
            (
                "scrollNormalizeTiming",
                "Experimental frame-timing normalization toggle; kept out of stable CLI schema until its UX/default behavior graduates."
            ),
        ]
        for exemption in explicitRootPreferenceExemptions {
            XCTAssertFalse(exemption.reason.isEmpty, "Root preference exemption '\(exemption.field)' must document a non-empty reason.")
        }
        let accounted = knownContainerFields
            .union(knownInternalRuntimeFields)
            .union(explicitRootPreferenceExemptions.map(\.field))

        for child in Mirror(reflecting: Options()).children {
            guard let label = child.label else { continue }
            XCTAssertTrue(
                accounted.contains(label) || isGlobalSettingCovered(label),
                "Unaccounted top-level Options.\(label) property detected (e.g. new container or persisted preference bypassing container reflection). Register it in OptionsSchema/CLIOptionRegistry or explicitly document internal runtime state. \(Self.fixInstruction)"
            )
        }
    }
}
