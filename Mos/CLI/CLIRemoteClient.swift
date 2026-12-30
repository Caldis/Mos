//
//  CLIRemoteClient.swift
//  Mos
//  CLI 侧 IPC 客户端: 探测/连接运行实例的 CFMessagePort, JSON 帧请求应答
//  Created by Caldis on 2026/8/29.
//  Copyright © 2026 Caldis. All rights reserved.
//

import Foundation

final class CLIRemoteClient {

    private let port: CFMessagePort

    private init(port: CFMessagePort) {
        self.port = port
    }

    /// 端口存在 (新版 Mos 在运行) 时返回客户端, 否则 nil
    static func connect() -> CLIRemoteClient? {
        guard let port = CFMessagePortCreateRemote(nil, CLIOfflineStore.portName as CFString) else { return nil }
        return CLIRemoteClient(port: port)
    }

    enum RequestError: Error {
        /// 传输失败 (超时/端口失效) → exit 2
        case transport(String)
        /// 服务端拒绝 (校验失败等) → exit 4
        case server(String)
    }

    /// 发送一帧请求并等待应答
    func request(op: String, payload: [String: Any] = [:], timeout: TimeInterval = 3.0) -> Result<[String: Any], RequestError> {
        let envelope: [String: Any] = [
            "v": CLIRemoteServer.protocolVersion,
            "id": UUID().uuidString,
            "op": op,
            "payload": payload,
        ]
        guard JSONSerialization.isValidJSONObject(envelope),
              let requestData = try? JSONSerialization.data(withJSONObject: envelope) else {
            return .failure(.transport("failed to encode request"))
        }
        var unmanagedReply: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            port, 0, requestData as CFData,
            1.0, timeout,
            CFRunLoopMode.defaultMode.rawValue, &unmanagedReply
        )
        guard status == kCFMessagePortSuccess, let replyData = unmanagedReply?.takeRetainedValue() as Data? else {
            return .failure(.transport("request timed out or the port went away (Mos may be busy or its main thread blocked; try again, or restart Mos)"))
        }
        guard let reply = (try? JSONSerialization.jsonObject(with: replyData)) as? [String: Any] else {
            return .failure(.transport("malformed reply"))
        }
        if reply["ok"] as? Bool == true {
            return .success(reply["data"] as? [String: Any] ?? [:])
        }
        let message = reply["error"] as? String ?? "server rejected the request"
        return .failure(.server(message))
    }
}
