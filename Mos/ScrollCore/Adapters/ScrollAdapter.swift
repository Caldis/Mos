//
//  ScrollAdapter.swift
//  Mos
//  应用滚动适配器的接入协议
//
//  适配器为个别应用提供替代的滚动输出: 光标位于目标窗口内时, 原始滚轮事件在 session 层被接管,
//  经 ScrollCore 的翻转与平滑决策后, 由适配器的输出端按目标应用能识别的形式投递。
//  接入规范见 .agents/docs/scroll-adapters.md
//

import Cocoa

/// Application and version constraints for the scene catalog.
struct ScrollAdapterDescriptor {
    /// 稳定标识, 用于日志
    let identifier: String
    /// 目标应用的 bundle identifier
    let bundleIdentifiers: Set<String>
    /// 最低系统版本; 低于该版本时适配器不会被创建, 也不会注册任何监听
    let minimumSystemVersion: OperatingSystemVersion
}

/// 平滑帧的输出端。全部方法在 ScrollDispatchContext 的投递队列上串行调用
protocol ScrollOutputSink: AnyObject {
    /// 一帧平滑位移 (像素, 已含翻转与速度)
    func frame(y: Double, x: Double, at location: CGPoint)
    /// 平滑会话结束、刹停或复位; 没有进行中的手势时应为空操作
    func end(at location: CGPoint)
    /// 未平滑的轴原样放行前调用, 用于同步目标应用额外读取的字段。在 tap 回调线程调用
    func preparePassthrough(_ event: CGEvent, reversedY: Bool, reversedX: Bool, clearedY: Bool, clearedX: Bool)
}

extension ScrollOutputSink {
    func preparePassthrough(_ event: CGEvent, reversedY: Bool, reversedX: Bool, clearedY: Bool, clearedX: Bool) {}
}

/// 一次 session 层接管的路由信息
struct ScrollAdapterRoute {
    /// 用于查找例外应用设置的目标应用
    let application: NSRunningApplication
    let sink: ScrollOutputSink
}

/// 应用滚动适配器。生命周期方法与命中测试均在主线程调用
protocol ScrollAdapter: AnyObject {
    var descriptor: ScrollAdapterDescriptor { get }
    /// 目标应用启动, 或 Mos 启用滚动时目标应用已在运行
    func activate(_ application: NSRunningApplication)
    /// 目标应用退出, 或 Mos 停用滚动
    func deactivate()
    /// 激活期间的低频刷新 (目标应用在前台时每 0.25 秒, 否则每 1 秒), 用于更新窗口矩形等缓存
    func refresh()
    /// 位于捕获热路径: 只读缓存或做有缓存的廉价查询, 返回 nil 表示放行该位置的事件
    func route(at location: CGPoint) -> ScrollAdapterRoute?
}

/// The factory runs after both the system and running application match.
struct ScrollAdapterRegistration {
    let descriptor: ScrollAdapterDescriptor
    let make: () -> ScrollAdapter?

    func isSupported(on version: OperatingSystemVersion) -> Bool {
        let minimum = descriptor.minimumSystemVersion
        return (version.majorVersion, version.minorVersion, version.patchVersion)
            >= (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
    }
}

/// One live adapter per registration. Removed instances own their final
/// gesture until the serial posting queue drains, even after a rapid restart.
final class ScrollAdapterSessions {
    struct Target {
        let registration: ScrollAdapterRegistration
        let application: NSRunningApplication

        var key: String { registration.descriptor.identifier }
    }

    private struct Binding {
        let application: NSRunningApplication
        let adapter: ScrollAdapter
    }
    private var bindings: [String: Binding] = [:]

    func contains(_ application: NSRunningApplication) -> Bool {
        bindings.values.contains { $0.application.isEqual(application) }
    }

    func reconcile(_ targets: [Target]) -> [ScrollAdapter]? {
        var changed = false
        for (key, binding) in bindings {
            if !binding.application.isTerminated, targets.contains(where: {
                $0.key == key && binding.application.isEqual($0.application)
            }) { continue }
            bindings.removeValue(forKey: key)
            changed = true
            if let context = ScrollDispatchContext.shared.currentContext(),
               context.route.sink != nil, context.targetPID == binding.application.processIdentifier {
                ScrollPoster.shared.stop(.TrackingEnd)
            }
            ScrollDispatchContext.shared.afterPendingAdapterOutput { binding.adapter.deactivate() }
        }
        for target in targets where bindings[target.key] == nil && !target.application.isTerminated {
            guard let adapter = target.registration.make() else { continue }
            adapter.activate(target.application)
            bindings[target.key] = Binding(application: target.application, adapter: adapter)
            changed = true
        }
        guard changed else { return nil }
        return bindings.keys.sorted().compactMap { bindings[$0]?.adapter }
    }
}
