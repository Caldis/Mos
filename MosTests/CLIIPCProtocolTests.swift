import XCTest
@testable import Mos_Debug

/// IPC 帧编解码、服务端 dispatch 与真实 CFMessagePort 回环.
/// XCTest 下 flushPendingSaves 被跳过 (真实写入不发生), 观察者未注册副作用.
final class CLIIPCProtocolTests: XCTestCase {

    private let server = CLIRemoteServer()

    private func roundTrip(op: String, payload: [String: Any] = [:]) -> [String: Any] {
        let request: [String: Any] = ["v": 1, "id": UUID().uuidString, "op": op, "payload": payload]
        let requestData = try! JSONSerialization.data(withJSONObject: request)
        let replyData = server.handle(requestData: requestData)
        return try! JSONSerialization.jsonObject(with: replyData) as! [String: Any]
    }

    func testHelloFrameShape() {
        let request: [String: Any] = ["v": 1, "id": "test-id-1", "op": "hello", "payload": [String: Any]()]
        let replyData = server.handle(requestData: try! JSONSerialization.data(withJSONObject: request))
        let reply = try! JSONSerialization.jsonObject(with: replyData) as! [String: Any]
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["id"] as? String, "test-id-1", "reply must echo the request id")
        XCTAssertEqual(reply["v"] as? Int, CLIRemoteServer.protocolVersion)
        XCTAssertTrue(reply["error"] is NSNull)
        let data = reply["data"] as! [String: Any]
        XCTAssertNotNil(data["appVersion"])
        XCTAssertNotNil(data["accessibility"])
        XCTAssertNotNil(data["diagnosticCapture"])
    }

    func testMalformedFrameIsRejectedGracefully() {
        let reply = try! JSONSerialization.jsonObject(with: server.handle(requestData: Data("not json".utf8))) as! [String: Any]
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertNotNil(reply["error"] as? String)
        let unknownOp = roundTrip(op: "frobnicate")
        XCTAssertEqual(unknownOp["ok"] as? Bool, false)
    }

    func testGetReturnsEveryGlobalSetting() {
        let reply = roundTrip(op: "get", payload: ["keyPaths": [String]()])
        let values = (reply["data"] as! [String: Any])["values"] as! [String: Any]
        for setting in CLIOptionRegistry.globalSettings {
            XCTAssertNotNil(values[setting.keyPath], "get must return \(setting.keyPath)")
        }
        let bad = roundTrip(op: "get", payload: ["keyPaths": ["no.such"]])
        XCTAssertEqual(bad["ok"] as? Bool, false)
    }

    func testLiveSceneAssignmentsAreIndependentAndValidateBeforeApplying() throws {
        let options = Options.shared
        let original = options.scenes
        defer { options.scenes = original }
        options.scenes = ScrollSceneSettings()
        let ids = ScrollSceneID.allCases
        let assignments: [[String: Any]] = ids.enumerated().map {
            ["keyPath": $0.element.preferenceKey, "value": $0.offset.isMultiple(of: 2)]
        }
        let bad = roundTrip(op: "set", payload: [
            "assignments": assignments + [["keyPath": "scenes.unknown", "value": true]]
        ])
        XCTAssertEqual(bad["ok"] as? Bool, false)
        XCTAssertEqual(options.scenes, ScrollSceneSettings())
        let reply = roundTrip(op: "set", payload: ["assignments": assignments])
        XCTAssertEqual(reply["ok"] as? Bool, true)
        let read = roundTrip(op: "get", payload: ["keyPaths": ids.map(\.preferenceKey)])
        let data = try XCTUnwrap(read["data"] as? [String: Any])
        let values = try XCTUnwrap(data["values"] as? [String: Bool])
        for (i, id) in ids.enumerated() {
            XCTAssertEqual(values[id.preferenceKey], i.isMultiple(of: 2))
            XCTAssertEqual(options.scenes[id], i.isMultiple(of: 2))
        }
    }

    /// set: 校验→应用→回显; 结束后恢复原值 (in-memory only, flush 在 XCTest 下跳过)
    func testSetAppliesAndEchoesEffectiveValues() {
        let original = Options.shared.update.checkOnAppStart
        defer { Options.shared.update.checkOnAppStart = original }

        let reply = roundTrip(op: "set", payload: [
            "assignments": [["keyPath": "update.checkOnAppStart", "value": !original]],
        ])
        XCTAssertEqual(reply["ok"] as? Bool, true)
        let applied = (reply["data"] as! [String: Any])["applied"] as! [String: Any]
        XCTAssertEqual(applied["update.checkOnAppStart"] as? Bool, !original, "set must echo the effective value")
        XCTAssertEqual(Options.shared.update.checkOnAppStart, !original, "set must mutate the live options")

        // 服务端防御性校验: 越界值被拒, 不应用
        let bad = roundTrip(op: "set", payload: [
            "assignments": [["keyPath": "scroll.speed", "value": 999]],
        ])
        XCTAssertEqual(bad["ok"] as? Bool, false)
    }

    /// per-app upsert/remove (in-memory; 结束后清理)
    func testAppUpsertAndRemove() {
        let path = "/tmp/CLIIPCProtocolTests.app"
        defer { Options.shared.application.applications.remove(from: path) }

        let upsert = roundTrip(op: "appUpsert", payload: [
            "path": path,
            "assignments": [
                ["keyPath": "scrollMode", "value": "custom"],
                ["keyPath": "scroll.smooth", "value": false],
                ["keyPath": "buttonMode", "value": "disabled"],
                ["keyPath": "includedInScrollAllowlist", "value": false],
            ],
        ])
        XCTAssertEqual(upsert["ok"] as? Bool, true)
        let entry = (upsert["data"] as! [String: Any])["application"] as! [String: Any]
        XCTAssertEqual(entry["scrollMode"] as? String, "custom")
        XCTAssertEqual(entry["inherit"] as? Bool, false)
        XCTAssertEqual(entry["buttonMode"] as? String, "disabled")
        XCTAssertEqual(entry["includedInScrollAllowlist"] as? Bool, false)
        XCTAssertEqual((entry["scroll"] as? [String: Any])?["smooth"] as? Bool, false)
        XCTAssertNotNil(Options.shared.application.applications.get(by: path), "entry must land in the live list")

        // requireExisting 对不存在的 path 报错
        let missing = roundTrip(op: "appUpsert", payload: [
            "path": "/tmp/NoSuchEntry.app", "assignments": [[String: Any]](), "requireExisting": true,
        ])
        XCTAssertEqual(missing["ok"] as? Bool, false)

        let remove = roundTrip(op: "appRemove", payload: ["path": path])
        XCTAssertEqual(remove["ok"] as? Bool, true)
        XCTAssertNil(Options.shared.application.applications.get(by: path))
        let removeAgain = roundTrip(op: "appRemove", payload: ["path": path])
        XCTAssertEqual(removeAgain["ok"] as? Bool, false, "removing a missing entry must fail")
    }

    /// 真实 CFMessagePort 回环 (进程内注册+请求)
    func testRealMessagePortLoopback() {
        let portName = "com.caldis.Mos.test.cli.\(UUID().uuidString)"
        let loopbackServer = CLIRemoteServer()
        loopbackServer.start(portName: portName)
        defer { loopbackServer.stop() }

        guard let remote = CFMessagePortCreateRemote(nil, portName as CFString) else {
            XCTFail("cannot connect to loopback port")
            return
        }
        let request: [String: Any] = ["v": 1, "id": "loopback", "op": "hello", "payload": [String: Any]()]
        let requestData = try! JSONSerialization.data(withJSONObject: request)
        var unmanagedReply: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(remote, 0, requestData as CFData, 2.0, 2.0, CFRunLoopMode.defaultMode.rawValue, &unmanagedReply)
        XCTAssertEqual(status, kCFMessagePortSuccess)
        guard let replyData = unmanagedReply?.takeRetainedValue() as Data? else {
            XCTFail("no reply data")
            return
        }
        let reply = try! JSONSerialization.jsonObject(with: replyData) as! [String: Any]
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["id"] as? String, "loopback")
    }
}
