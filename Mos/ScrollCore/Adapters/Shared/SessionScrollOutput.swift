//
//  SessionScrollOutput.swift
//  Mos
//  经 session 层投递连续滚动帧的输出端
//
//  部分系统进程 (如 Dock 文件夹网格) 只在滚动事件经 WindowServer 的 session 路由送达时才能连续滚动,
//  CGEventPostToPid 直投的帧会被按行步进处理。该输出端为每帧新建事件并投递到 session 层:
//  - 新建事件的 location 取创建时的光标位置, 光标移动时不会被拉回原始滚轮事件的位置
//  - 帧带 session 合成标记, 两个 tap 均跳过; 目标窗口关闭后被重新命中到其他进程的帧由 ScrollCore 丢弃
//

import Cocoa

final class SessionScrollSink: ScrollOutputSink {

    /// 投递函数, 单测可替换
    private let post: (CGEvent) -> Void

    init(post: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }) {
        self.post = post
    }

    func frame(y: Double, x: Double, at location: CGPoint) {
        guard let event = Self.makeFrame(y: y, x: x) else { return }
        post(event)
    }

    /// 没有手势状态, 无需收尾
    func end(at location: CGPoint) {}

    /// 构造一帧连续滚动事件 (像素)。行位移写入时会重算定点与像素位移, 因此先写行位移再写精确值
    static func makeFrame(y: Double, x: Double) -> CGEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) else {
            return nil
        }
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64((y / 8.0).rounded()))
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64((x / 8.0).rounded()))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: y)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: x)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: y)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: x)
        event.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1.0)
        ScrollUtils.shared.markSyntheticSessionEvent(event)
        return event
    }
}
