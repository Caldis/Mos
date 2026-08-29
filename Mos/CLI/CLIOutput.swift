//
//  CLIOutput.swift
//  Mos
//  CLI 输出唯一出口: --json 时 stdout 输出单行信封 {"ok","error","data"}, 人类消息走 stderr
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

struct CLIOutput {

    let json: Bool

    /// 成功输出. json 模式输出信封; 人类模式输出 human 文本 (为空则不输出)
    /// data 必须是 JSONSerialization 兼容的字典
    @discardableResult
    func succeed(data: [String: Any] = [:], human: String? = nil) -> Int32 {
        if json {
            emitEnvelope(ok: true, error: nil, data: data)
        } else if let human = human, !human.isEmpty {
            print(human)
        }
        return CLIExitCode.success.rawValue
    }

    /// 失败输出并返回对应退出码
    func fail(_ code: CLIExitCode, error message: String) -> Int32 {
        if json {
            emitEnvelope(ok: false, error: message, data: [:])
        } else {
            FileHandle.standardError.write(Data("mos: \(message)\n".utf8))
        }
        return code.rawValue
    }

    /// 人类提示 (始终走 stderr, 不污染 json stdout)
    func note(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }

    private func emitEnvelope(ok: Bool, error: String?, data: [String: Any]) {
        var envelope: [String: Any] = ["ok": ok, "data": data]
        envelope["error"] = error ?? NSNull()
        guard JSONSerialization.isValidJSONObject(envelope),
              let bytes = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]) else {
            // 信封自身序列化失败属于编程错误, 输出最小合法信封保证消费方可解析
            print("{\"ok\":false,\"error\":\"internal: envelope serialization failed\",\"data\":{}}")
            return
        }
        print(String(data: bytes, encoding: .utf8) ?? "{\"ok\":false,\"error\":\"internal: envelope encoding failed\",\"data\":{}}")
    }
}
