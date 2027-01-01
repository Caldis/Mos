//
//  ScrubbableNumberField.swift
//  Mos
//  Horizontal drag-to-scrub numeric field (Shift for fine step, click to type).
//

import Cocoa

final class ScrubbableNumberField: NSTextField {

    var minimumValue: Double = 0
    var maximumValue: Double = 100
    var fractionDigits: Int = 2
    var scrubPerPoint: Double = 0.02
    var scrubStep: Double = 0.1 // 0 disables snapping
    var fineScrubMultiplier: Double = 0.2
    var fineScrubStep: Double = 0.01 // 0 uses fractionDigits precision
    var clickTolerance: CGFloat = 3

    /// Fired when the user scrubs or commits a typed value.
    /// `isContinuous` is `true` during active horizontal scrubbing and `false` on release, revert, or text commit.
    var onValueChange: ((_ value: Double, _ isContinuous: Bool) -> Void)?
    private(set) var numericValue: Double = 0

    private var allowEditingFocus = false
    private var outsideClickMonitor: Any?
    private var cursorTrackingArea: NSTrackingArea?

    deinit {
        removeOutsideClickMonitor()
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled, currentEditor() != nil {
                _ = abortEditing()
            }
            window?.invalidateCursorRects(for: self)
        }
    }

    override var acceptsFirstResponder: Bool {
        return isEnabled && allowEditingFocus
    }

    func configure(
        min: Double,
        max: Double,
        fractionDigits: Int = 2,
        scrubPerPoint: Double,
        scrubStep: Double = 0.1,
        fineScrubMultiplier: Double = 0.2,
        fineScrubStep: Double = 0.01
    ) {
        self.minimumValue = min
        self.maximumValue = max
        self.fractionDigits = fractionDigits
        self.scrubPerPoint = scrubPerPoint
        self.scrubStep = scrubStep
        self.fineScrubMultiplier = fineScrubMultiplier
        self.fineScrubStep = fineScrubStep

        // Tabular digits prevent horizontal jitter while scrubbing.
        alignment = .center
        let pointSize = font?.pointSize ?? NSFont.systemFontSize(for: .mini)
        font = NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .regular)

        // Parse and clamp manually to avoid NSNumberFormatter modal alerts or raw IBAction sends.
        formatter = nil
        target = nil
        action = nil
        (cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
    }

    /// Updates the displayed value programmatically without firing `onValueChange`.
    /// Preserves finite out-of-range legacy/CLI values so loading the panel does not overwrite stored config.
    func setNumericValue(_ rawValue: Double) {
        let displayValue = Self.round(rawValue, fallback: minimumValue, fractionDigits: fractionDigits)
        numericValue = displayValue
        if currentEditor() == nil {
            super.stringValue = Self.format(displayValue, fractionDigits: fractionDigits)
        }
    }

    override func resetCursorRects() {
        if isEnabled, currentEditor() == nil {
            // Skip super.resetCursorRects() so NSTextFieldCell does not install an I-beam
            // cursor rect over the digits while in scrub mode.
            addCursorRect(bounds, cursor: .resizeLeftRight)
        } else {
            super.resetCursorRects()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = cursorTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if isEnabled, currentEditor() == nil {
            NSCursor.resizeLeftRight.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            removeOutsideClickMonitor()
            allowEditingFocus = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func abortEditing() -> Bool {
        let result = super.abortEditing()
        removeOutsideClickMonitor()
        allowEditingFocus = false
        super.stringValue = Self.format(numericValue, fractionDigits: fractionDigits)
        window?.invalidateCursorRects(for: self)
        return result
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }

        if currentEditor() != nil {
            super.mouseDown(with: event)
            return
        }

        guard let window = window else {
            super.mouseDown(with: event)
            return
        }

        let startPoint = event.locationInWindow
        let startValue = numericValue
        var runningValue = startValue
        var lastPoint = startPoint
        var isScrubbing = false
        var didEmitScrubChange = false
        var didPushCursor = false

        defer {
            if didPushCursor {
                NSCursor.pop()
            }
            window.invalidateCursorRects(for: self)
        }

        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp, .keyDown]
        while let nextEvent = window.nextEvent(matching: mask) {
            switch nextEvent.type {
            case .leftMouseDragged:
                let point = nextEvent.locationInWindow
                let dx: CGFloat
                if !isScrubbing {
                    let totalDX = point.x - startPoint.x
                    let totalDY = point.y - startPoint.y
                    if hypot(totalDX, totalDY) < clickTolerance {
                        continue
                    }
                    isScrubbing = true
                    NSCursor.resizeLeftRight.push()
                    didPushCursor = true
                    if window.firstResponder is NSTextView {
                        window.makeFirstResponder(nil)
                    }
                    dx = Self.deadZoneAdjustedDelta(totalDX, tolerance: clickTolerance)
                } else {
                    dx = point.x - lastPoint.x
                }
                lastPoint = point
                guard dx != 0 else { continue }

                let isFine = nextEvent.modifierFlags.contains(.shift)
                runningValue = Self.stepScrubValue(
                    current: runningValue,
                    deltaX: dx,
                    perPoint: scrubPerPoint,
                    isFine: isFine,
                    fineMultiplier: fineScrubMultiplier,
                    min: minimumValue,
                    max: maximumValue
                )
                if applyScrubbedValue(runningValue, isFine: isFine) {
                    didEmitScrubChange = true
                }

            case .leftMouseUp:
                if isScrubbing {
                    if didEmitScrubChange {
                        onValueChange?(numericValue, false)
                    }
                } else {
                    beginTextEditing()
                }
                return

            case .keyDown:
                // Escape: revert scrub.
                if nextEvent.keyCode == 53 {
                    if isScrubbing, didEmitScrubChange {
                        setNumericValue(startValue)
                        onValueChange?(startValue, false)
                    }
                    return
                }

            default:
                break
            }
        }
    }

    @objc(textView:doCommandBySelector:)
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // Commit via the same responder resignation path as clicking outside,
            // avoiding NSTextField's Return-key re-selection of the field editor.
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            _ = abortEditing()
            return true
        }
        return false
    }

    override func textDidEndEditing(_ notification: Notification) {
        let rawText = (notification.object as? NSText)?.string ?? currentEditor()?.string ?? stringValue
        let movementRaw = (notification.userInfo?["NSTextMovement"] as? NSNumber)?.intValue
        let wasCancelled = movementRaw == NSTextMovement.cancel.rawValue

        allowEditingFocus = false
        removeOutsideClickMonitor()
        super.textDidEndEditing(notification)
        window?.invalidateCursorRects(for: self)

        if wasCancelled {
            super.stringValue = Self.format(numericValue, fractionDigits: fractionDigits)
            return
        }

        if let parsed = Self.parse(rawText) {
            let committed = Self.quantize(
                parsed,
                min: minimumValue,
                max: maximumValue,
                fractionDigits: fractionDigits
            )
            let changed = committed != numericValue
            numericValue = committed
            super.stringValue = Self.format(committed, fractionDigits: fractionDigits)
            if changed {
                onValueChange?(committed, false)
            }
        } else {
            super.stringValue = Self.format(numericValue, fractionDigits: fractionDigits)
        }
    }

    // MARK: - Private Helpers

    private func beginTextEditing() {
        guard isEnabled, let window = window else { return }
        allowEditingFocus = true
        if window.makeFirstResponder(self) {
            currentEditor()?.selectAll(nil)
            installOutsideClickMonitor()
            window.invalidateCursorRects(for: self)
        } else {
            allowEditingFocus = false
        }
    }

    @discardableResult
    private func applyScrubbedValue(_ runningValue: Double, isFine: Bool) -> Bool {
        let activeStep = isFine ? fineScrubStep : scrubStep
        let quantized = Self.quantize(
            runningValue,
            min: minimumValue,
            max: maximumValue,
            step: activeStep,
            fractionDigits: fractionDigits
        )
        guard quantized != numericValue else { return false }
        numericValue = quantized
        super.stringValue = Self.format(quantized, fractionDigits: fractionDigits)
        onValueChange?(quantized, true)
        return true
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self = self,
                  let window = self.window,
                  event.window === window,
                  self.currentEditor() != nil else {
                return event
            }
            let location = self.convert(event.locationInWindow, from: nil)
            if !self.bounds.contains(location) {
                window.makeFirstResponder(nil)
            }
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    // MARK: - Pure Value Helpers

    // Subtract dead-zone threshold so the first scrub tick doesn't jump.
    static func deadZoneAdjustedDelta(_ totalDelta: CGFloat, tolerance: CGFloat) -> CGFloat {
        if totalDelta > tolerance {
            return totalDelta - tolerance
        } else if totalDelta < -tolerance {
            return totalDelta + tolerance
        }
        return 0
    }

    // Clamp each step so reversing at bounds responds immediately.
    static func stepScrubValue(
        current: Double,
        deltaX: CGFloat,
        perPoint: Double,
        isFine: Bool,
        fineMultiplier: Double,
        min minValue: Double,
        max maxValue: Double
    ) -> Double {
        let lower = Swift.min(minValue, maxValue)
        let upper = Swift.max(minValue, maxValue)
        let multiplier = isFine ? fineMultiplier : 1.0
        let next = current + Double(deltaX) * perPoint * multiplier
        guard next.isFinite else { return lower }
        return Swift.min(Swift.max(next, lower), upper)
    }

    static func round(_ raw: Double, fallback: Double, fractionDigits: Int) -> Double {
        guard raw.isFinite else { return fallback }
        let factor = pow(10.0, Double(Swift.max(0, fractionDigits)))
        let rounded = (raw * factor).rounded() / factor
        return rounded == 0 ? 0 : rounded
    }

    static func quantize(
        _ raw: Double,
        min minValue: Double,
        max maxValue: Double,
        step: Double = 0,
        fractionDigits: Int
    ) -> Double {
        let lower = Swift.min(minValue, maxValue)
        let upper = Swift.max(minValue, maxValue)
        guard raw.isFinite else { return lower }
        var value = Swift.min(Swift.max(raw, lower), upper)
        if step > 0 {
            value = (value / step).rounded() * step
        }
        let normalized = Self.round(value, fallback: lower, fractionDigits: fractionDigits)
        return Swift.min(Swift.max(normalized, lower), upper)
    }

    // Accepts spaces, Unicode minus, and single decimal comma.
    static func parse(_ input: String) -> Double? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        text = text
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: " ", with: "")
        if !text.contains("."), text.filter({ $0 == "," }).count == 1 {
            text = text.replacingOccurrences(of: ",", with: ".")
        } else {
            text = text.replacingOccurrences(of: ",", with: "")
        }
        guard let parsed = Double(text), parsed.isFinite else { return nil }
        return parsed
    }

    static func format(_ value: Double, fractionDigits: Int) -> String {
        let digits = Swift.max(0, fractionDigits)
        return String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
