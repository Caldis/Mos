//
//  LogiThumbWheelGesture.swift
//  Mos
//  Turns a diverted HID++ thumb wheel (feature 0x2150) into two virtual buttons:
//  Thumb Wheel Left / Right. Protocol layout follows Solaar (diversion.py, settings_templates.py).
//

import Foundation

/// Quantizes thumb wheel rotation into discrete triggers.
///
/// A trigger needs a full `threshold` of rotation in one direction since the last trigger,
/// so the action rate follows how far the wheel turns, not how often the device reports (#953).
/// A turn larger than the threshold fires once; the remainder is dropped instead of bursting.
struct LogiThumbWheelGesture {

    enum Direction: Equatable {
        case left
        case right
    }

    /// Rotation units per trigger, in the wheel's diverted resolution.
    /// ponytail: a guess until calibrated on a real MX Master 3; the debug panel logs raw rotation.
    static let defaultThreshold = 30

    let threshold: Int
    private var accumulated = 0

    init(threshold: Int = defaultThreshold) {
        self.threshold = threshold
    }

    mutating func feed(rotation: Int, isNewTurn: Bool) -> Direction? {
        if isNewTurn || (accumulated > 0 && rotation < 0) || (accumulated < 0 && rotation > 0) {
            accumulated = 0
        }
        accumulated += rotation
        // Positive rotation is the thumb moving left (measured on an MX Master 3 over BLE).
        if accumulated >= threshold {
            accumulated = 0
            return .left
        }
        if accumulated <= -threshold {
            accumulated = 0
            return .right
        }
        return nil
    }

    mutating func reset() {
        accumulated = 0
    }

    // MARK: - HID++ 0x2150 packets

    /// Parses a rotation notification: function 0 with software id 0 (responses carry Mos's id).
    /// Payload: rotation (signed big-endian int16), timestamp (2), rotation status (0/1 = turn start).
    static func parseNotification<Report: RandomAccessCollection>(
        _ report: Report
    ) -> (rotation: Int, isNewTurn: Bool)? where Report.Element == UInt8, Report.Index == Int {
        guard report.count >= 9 else { return nil }
        let base = report.startIndex
        guard report[base + 3] == 0x00 else { return nil }
        let raw = (UInt16(report[base + 4]) << 8) | UInt16(report[base + 5])
        return (rotation: Int(Int16(bitPattern: raw)), isNewTurn: report[base + 8] <= 0x01)
    }

    /// setThumbwheelReporting (function 2) params: divert bit, invert byte kept as the device reported it.
    static func reportingParams(divert: Bool, invertByte: UInt8) -> [UInt8] {
        return [divert ? 0x01 : 0x00, invertByte]
    }

    /// Divert only while a binding uses the wheel, or while recording a trigger.
    /// Otherwise the wheel keeps scrolling horizontally through macOS.
    static func shouldDivert(boundMosCodes: Set<UInt16>, isRecording: Bool) -> Bool {
        return isRecording
            || boundMosCodes.contains(LogiCIDDirectory.thumbWheelLeftCode)
            || boundMosCodes.contains(LogiCIDDirectory.thumbWheelRightCode)
    }

    static func mosCode(for direction: Direction) -> UInt16 {
        switch direction {
        case .left: return LogiCIDDirectory.thumbWheelLeftCode
        case .right: return LogiCIDDirectory.thumbWheelRightCode
        }
    }
}
