//
//  CLIRemoteServer.swift
//  Mos
//  App 内 CLI 端口: CFMessagePort 请求应答, 主线程 runloop 上经 registry 修改 Options.shared,
//  同步 flush 后回显生效值 (verify-after-write). 仅由 AppDelegate start/stop.
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Cocoa

final class CLIRemoteServer {

    static let shared = CLIRemoteServer()
    static let protocolVersion = 1

    private var localPort: CFMessagePort?
    private var source: CFRunLoopSource?

    func start(portName: String = CLIOfflineStore.portName) {
        guard localPort == nil else { return }
        var context = CFMessagePortContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: CFMessagePortCallBack = { _, _, data, info in
            guard let info = info else { return nil }
            let server = Unmanaged<CLIRemoteServer>.fromOpaque(info).takeUnretainedValue()
            let reply = server.handle(requestData: (data as Data?) ?? Data())
            return Unmanaged.passRetained(reply as CFData)
        }
        guard let port = CFMessagePortCreateLocal(nil, portName as CFString, callback, &context, nil) else {
            NSLog("CLIRemoteServer: failed to create local port %@", portName)
            return
        }
        localPort = port
        source = CFMessagePortCreateRunLoopSource(nil, port, 0)
        // commonModes: 菜单追踪/模态期间尽量保持可用; 主线程被真正阻塞时客户端按超时退出
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        NSLog("Module initialized: CLIRemoteServer (%@)", portName)
    }

    func stop() {
        if let source = source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let localPort = localPort {
            CFMessagePortInvalidate(localPort)
        }
        source = nil
        localPort = nil
    }

    // MARK: - 请求处理 (主线程)

    /// 处理一帧请求, 返回一帧应答 (供 IPC 协议单测直接调用)
    func handle(requestData: Data) -> Data {
        let requestID: Any
        let response: [String: Any]
        if let request = (try? JSONSerialization.jsonObject(with: requestData)) as? [String: Any],
           let op = request["op"] as? String {
            requestID = request["id"] ?? NSNull()
            let payload = request["payload"] as? [String: Any] ?? [:]
            response = handle(op: op, payload: payload)
        } else {
            requestID = NSNull()
            response = ["ok": false, "error": "malformed request frame", "data": [String: Any]()]
        }
        var envelope: [String: Any] = response
        envelope["v"] = CLIRemoteServer.protocolVersion
        envelope["id"] = requestID
        // 写操作成功后通知可见的偏好面板重新同步 (主线程)
        if let request = (try? JSONSerialization.jsonObject(with: requestData)) as? [String: Any],
           let op = request["op"] as? String,
           ["set", "appUpsert", "appRemove", "importConfig"].contains(op),
           response["ok"] as? Bool == true {
            NotificationCenter.default.post(name: .mosOptionsChangedExternally, object: nil)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]) else {
            return Data("{\"v\":1,\"ok\":false,\"error\":\"internal: reply serialization failed\",\"data\":{}}".utf8)
        }
        return data
    }

    private func handle(op: String, payload: [String: Any]) -> [String: Any] {
        switch op {
        case "hello":
            let info = Bundle.main.infoDictionary
            return ok([
                "appVersion": info?["CFBundleShortVersionString"] as? String ?? "unknown",
                "build": info?["CFBundleVersion"] as? String ?? "unknown",
                "protocolVersion": CLIRemoteServer.protocolVersion,
                "accessibility": AXIsProcessTrusted(),
                "diagnosticCapture": DiagnosticCaptureController.shared.isEnabled,
            ])
        case "get":
            let requested = payload["keyPaths"] as? [String] ?? []
            let settings: [CLISetting]
            if requested.isEmpty {
                settings = CLIOptionRegistry.globalSettings
            } else {
                var resolved: [CLISetting] = []
                for keyPath in requested {
                    guard let setting = CLIOptionRegistry.globalSetting(named: keyPath) else {
                        return failure("unknown setting '\(keyPath)'")
                    }
                    resolved.append(setting)
                }
                settings = resolved
            }
            var values: [String: Any] = [:]
            for setting in settings { values[setting.keyPath] = CLILiveBridge.readValue(for: setting) }
            return ok(["values": values])
        case "set":
            guard let assignments = payload["assignments"] as? [[String: Any]], !assignments.isEmpty else {
                return failure("set: empty assignments")
            }
            // 先全量校验 (与 CLI 客户端相同的 registry 规则, 防御非本 CLI 的调用方)
            var validated: [(CLISetting, Any)] = []
            for assignment in assignments {
                guard let keyPath = assignment["keyPath"] as? String,
                      let setting = CLIOptionRegistry.globalSetting(named: keyPath) else {
                    return failure("unknown setting '\(assignment["keyPath"] ?? "?")'")
                }
                guard let value = assignment["value"] else { return failure("\(keyPath): missing value") }
                switch CLIOptionRegistry.validate(jsonValue: value, for: setting) {
                case let .failure(error): return failure(error.message)
                case let .success(canonical): validated.append((setting, canonical))
                }
            }
            // A multi-key edit should publish only the final set of enabled scenes.
            var applyError: String?
            Options.shared.performBatchUpdate {
                for (setting, canonical) in validated {
                    if let error = CLILiveBridge.apply(canonical, for: setting) {
                        applyError = error
                        return
                    }
                }
            }
            if let applyError { return failure(applyError) }
            Options.shared.flushPendingSaves()
            var applied: [String: Any] = [:]
            for (setting, _) in validated { applied[setting.keyPath] = CLILiveBridge.readValue(for: setting) }
            return ok(["applied": applied])
        case "appList":
            return ok(["applications": currentApplicationsJSON()])
        case "appUpsert":
            return handleAppUpsert(payload: payload)
        case "appRemove":
            guard let path = payload["path"] as? String, !path.isEmpty else {
                return failure("appRemove: missing path")
            }
            let applications = Options.shared.application.applications
            guard applications.get(by: path) != nil else {
                return failure("no per-app entry for '\(path)'")
            }
            applications.remove(from: path)
            Options.shared.flushPendingSaves()
            return ok(["removed": path])
        case "exportConfig":
            Options.shared.flushPendingSaves()
            guard let store = CLIOfflineStore.resolve() else {
                return failure("cannot access preferences domain")
            }
            return ok(["document": CLIConfigDocument.build(from: store)])
        case "importConfig":
            return handleImportConfig(payload: payload)
        case "debugStatus":
            return ok(DiagnosticCaptureController.shared.statusPayload())
        case "debugDoctor":
            switch DiagnosticCaptureController.shared.buildDoctorSnapshot() {
            case let .success(report):
                return ok(["report": report])
            case let .failure(error):
                return failure(error.message)
            }
        case "debugCaptureStart":
            let seconds: Int
            if let rawSeconds = payload["seconds"] {
                guard let number = rawSeconds as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue == number.doubleValue.rounded() else {
                    return failure("debugCaptureStart: seconds must be an integer")
                }
                seconds = number.intValue
            } else {
                seconds = DiagnosticCaptureController.defaultCaptureSeconds
            }
            let rawScope = payload["scope"] as? String ?? DiagnosticCaptureScope.scroll.rawValue
            guard let scope = DiagnosticCaptureScope(rawValue: rawScope) else {
                return failure("debugCaptureStart: unknown scope '\(rawScope)'")
            }
            switch DiagnosticCaptureController.shared.startCapture(seconds: seconds, scope: scope) {
            case let .success(data):
                return ok(data)
            case let .failure(error):
                return failure(error.message)
            }
        case "debugCaptureFinish":
            guard let sessionID = payload["sessionId"] as? String, !sessionID.isEmpty else {
                return failure("debugCaptureFinish: missing sessionId")
            }
            switch DiagnosticCaptureController.shared.finishCapture(sessionID: sessionID) {
            case let .success(report):
                return ok(["report": report])
            case let .failure(error):
                return failure(error.message)
            }
        case "debugCaptureCancel":
            let sessionID = payload["sessionId"] as? String
            let cancelled = DiagnosticCaptureController.shared.cancelCapture(sessionID: sessionID)
            return ok(["cancelled": cancelled])
        case "debugOff":
            DiagnosticCaptureController.shared.disable()
            return ok(DiagnosticCaptureController.shared.statusPayload())
        default:
            return failure("unknown op '\(op)'")
        }
    }

    // MARK: - per-app / config 处理

    private func currentApplicationsJSON() -> [[String: Any]] {
        guard let data = Options.shared.application.applications.json(),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return array
    }

    private func handleAppUpsert(payload: [String: Any]) -> [String: Any] {
        guard let path = payload["path"] as? String, !path.isEmpty else {
            return failure("appUpsert: missing path")
        }
        let assignments = payload["assignments"] as? [[String: Any]] ?? []
        let requireExisting = payload["requireExisting"] as? Bool ?? false
        let applications = Options.shared.application.applications
        let existing = applications.get(by: path)
        if requireExisting && existing == nil {
            return failure("no per-app entry for '\(path)' (use 'mos app add')")
        }
        guard var dict = (existing.flatMap { CLIAppEntryEditor.encodeEntry($0) })
                ?? CLIAppEntryEditor.encodeEntry(Application(path: path, scroll: Options.shared.scroll)) else {
            return failure("failed to encode the entry")
        }
        for assignment in assignments {
            guard let keyPath = assignment["keyPath"] as? String, let value = assignment["value"] else {
                return failure("appUpsert: malformed assignment")
            }
            switch CLIAppEntryEditor.validate(jsonValue: value, keyPath: keyPath) {
            case let .failure(error): return failure(error.message)
            case let .success(canonical): CLIAppEntryEditor.apply(canonical, keyPath: keyPath, to: &dict)
            }
        }
        switch CLIAppEntryEditor.decodeEntry(dict) {
        case let .failure(error):
            return failure(error.message)
        case let .success(application):
            if existing != nil {
                _ = applications.set(by: path, of: application)
            } else {
                applications.append(application)
            }
            Options.shared.flushPendingSaves()
            let entry = CLIAppEntryEditor.encodeEntry(application) ?? ["path": path]
            return ok(["application": entry])
        }
    }

    private func handleImportConfig(payload: [String: Any]) -> [String: Any] {
        guard let document = payload["document"] as? [String: Any] else {
            return failure("importConfig: missing document")
        }
        let replace = payload["replace"] as? Bool ?? false
        let lenient = payload["lenient"] as? Bool ?? false
        let validated: CLIConfigDocument.Validated
        switch CLIConfigDocument.validate(document, lenient: lenient) {
        case let .failure(error): return failure(error.message)
        case let .success(result): validated = result
        }
        // 标量/热键 + 绑定 + 应用: 放在单一事务内批量应用, 避免逐条触发全量观察者重编译
        var applicationsCount = 0
        var importError: String?
        Options.shared.performBatchUpdate {
            var assignments = validated.assignments
            if replace { assignments = CLIConfigDocument.fillingDefaults(assignments) }
            for (setting, canonical) in assignments {
                if let error = CLILiveBridge.apply(canonical, for: setting) {
                    importError = error
                    return
                }
            }
            // 按钮绑定 (逐字: 可识别部分入模型, 未知元素入保留区)
            var bindingsArray = validated.bindingsArray
            if replace && bindingsArray == nil { bindingsArray = [] }
            if let bindingsArray = bindingsArray {
                guard JSONSerialization.isValidJSONObject(bindingsArray),
                      let data = try? JSONSerialization.data(withJSONObject: bindingsArray) else {
                    importError = "buttons.binding: failed to encode"
                    return
                }
                let decoded = OptionsCodec.decodeButtonBindingsWithIndexedUnknowns(from: data)
                Options.shared.replaceButtonBindings(decoded.bindings, preservedIndexedUnknowns: decoded.unknownItems)
            }
            // 例外应用
            if let documentApplications = validated.applications {
                guard let data = try? JSONSerialization.data(withJSONObject: documentApplications) else {
                    importError = "applications: failed to encode"
                    return
                }
                let decodedResult = OptionsCodec.decodeApplicationsWithUnknowns(from: data)
                guard decodedResult.wasOuterArrayValid else {
                    importError = "applications: failed to decode"
                    return
                }
                if replace {
                    Options.shared.replaceApplications(
                        decodedResult.applications,
                        preservedUnknowns: decodedResult.unknownElements
                    )
                } else {
                    let applications = Options.shared.application.applications
                    for application in decodedResult.applications {
                        applications.upsert(application)
                    }
                }
                applicationsCount = decodedResult.applications.count
            }
        }
        if let importError { return failure(importError) }
        Options.shared.flushPendingSaves()
        let finalSettingsCount = (replace ? CLIConfigDocument.fillingDefaults(validated.assignments).count : validated.assignments.count)
            + ((validated.bindingsArray != nil || replace) ? 1 : 0)
        return ok([
            "settingsApplied": finalSettingsCount,
            "applicationsApplied": applicationsCount,
            "warnings": validated.warnings,
        ])
    }

    private func ok(_ data: [String: Any]) -> [String: Any] {
        return ["ok": true, "error": NSNull(), "data": data]
    }

    private func failure(_ message: String) -> [String: Any] {
        return ["ok": false, "error": message, "data": [String: Any]()]
    }
}

// MARK: - Live 桥接 (Options.shared 读写, 仅主线程)

enum CLILiveBridge {

    /// 读取运行实例的生效值 (JSON 兼容)
    static func readValue(for setting: CLISetting) -> Any {
        guard let storage = setting.storage else { return NSNull() }
        let options = Options.shared
        switch storage {
        case let .loginItem(path):
            return options[keyPath: path]
        case let .bool(_, _, path):
            return options[keyPath: path]
        case let .double(_, _, _, path):
            return options[keyPath: path]
        case let .hotkey(_, _, path):
            guard let hotkey = options[keyPath: path],
                  let canonical = CLIOptionRegistry.canonicalJSON(of: hotkey) else { return NSNull() }
            return canonical
        case .buttonBindings:
            guard let encoded = try? OptionsCodec.encodeButtonBindings(options.buttons.binding, mergingUnknowns: []),
                  let array = try? JSONSerialization.jsonObject(with: encoded) else { return [Any]() }
            return array
        case .applications:
            return NSNull()
        }
    }

    /// 应用已规范化的值到 Options.shared. 返回错误描述, nil 表示成功
    static func apply(_ canonical: Any, for setting: CLISetting) -> String? {
        guard let storage = setting.storage else {
            return "\(setting.keyPath): not writable at global scope"
        }
        let options = Options.shared
        switch storage {
        case let .loginItem(path):
            guard let flag = canonical as? Bool else { return "\(setting.keyPath): internal type mismatch" }
            options[keyPath: path] = flag // GeneralOptionsEffects 观察者负责对账系统登录项
            return nil
        case let .bool(_, _, path):
            guard let flag = canonical as? Bool else { return "\(setting.keyPath): internal type mismatch" }
            options[keyPath: path] = flag
            return nil
        case let .double(_, _, _, path):
            guard let number = canonical as? Double else { return "\(setting.keyPath): internal type mismatch" }
            options[keyPath: path] = number
            return nil
        case let .hotkey(_, _, path):
            if canonical is NSNull {
                options[keyPath: path] = nil
                return nil
            }
            guard let object = canonical as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let hotkey = try? JSONDecoder().decode(ScrollHotkey.self, from: data) else {
                return "\(setting.keyPath): internal hotkey mismatch"
            }
            options[keyPath: path] = hotkey
            return nil
        case .buttonBindings:
            guard let array = canonical as? [Any],
                  let data = try? JSONSerialization.data(withJSONObject: array) else {
                return "\(setting.keyPath): internal bindings mismatch"
            }
            // preservedUnknownBindings 保持不变, save 时由 Options 自动合并
            options.buttons.binding = OptionsCodec.decodeButtonBindingsWithUnknowns(from: data).bindings
            return nil
        case .applications:
            return "\(setting.keyPath): use 'mos app' commands"
        }
    }
}
