//
//  PreferencesScrollingViewController.swift
//  Mos
//  滚动选项界面
//  Created by Caldis on 2017/1/26.
//  Copyright © 2017年 Caldis. All rights reserved.
//

import Cocoa

class PreferencesScrollingViewController: NSViewController, ScrollOptionsContextProviding {

    // Target application
    // - Using when the VC is inside the Application Setting Popup
    var currentTargetApplication: Application? {
        willSet { commitPendingSliderCommits() }
    }
    // UI Elements
    @IBOutlet weak var scrollSmoothCheckBox: NSButton!
    @IBOutlet weak var scrollReverseCheckBox: NSButton!
    @IBOutlet weak var dashKeyBindButton: NSButton!
    @IBOutlet weak var dashKeyDelButton: NSButton!
    @IBOutlet weak var toggleKeyBindButton: NSButton!
    @IBOutlet weak var toggleKeyDelButton: NSButton!
    @IBOutlet weak var disableKeyBindButton: NSButton!
    @IBOutlet weak var disableKeyDelButton: NSButton!
    @IBOutlet weak var scrollStepSlider: NSSlider!
    @IBOutlet weak var scrollStepInput: ScrubbableNumberField!
    @IBOutlet weak var scrollStepStepper: NSStepper!
    @IBOutlet weak var scrollSpeedSlider: NSSlider!
    @IBOutlet weak var scrollSpeedInput: ScrubbableNumberField!
    @IBOutlet weak var scrollSpeedStepper: NSStepper!
    @IBOutlet weak var scrollDurationSlider: NSSlider!
    @IBOutlet weak var scrollDurationInput: ScrubbableNumberField!
    @IBOutlet weak var scrollDurationStepper: NSStepper!
    @IBOutlet weak var resetToDefaultsButton: NSButton!
    var resetButtonHeightConstraint: NSLayoutConstraint?
    // Constants
    let DefaultConfigForCompare = OPTIONS_SCROLL_DEFAULT()
    // KeyRecorder for custom hotkey recording
    private let keyRecorder = KeyRecorder()
    private weak var currentRecordingPopup: NSButton?
    private var lastResetButtonVisible: Bool?

    private enum SliderParameter: Hashable {
        case step, speed, duration
    }
    private static let sliderCommitThrottleInterval: TimeInterval = 0.12
    private var pendingSliderCommits: [SliderParameter: Double] = [:]
    private var sliderCommitWorkItem: DispatchWorkItem?
    #if DEBUG
    internal var isSliderDraggingProviderForTests: (() -> Bool)?
    internal var sliderCommitThrottleIntervalForTests: TimeInterval?
    #endif

    override func viewDidLoad() {
        // 配置可拖拽数值输入框 (禁止自动 Focus, 等宽数字避免拖动时文本抖动)
        configureNumericInputs()
        // 创建高度约束
        resetButtonHeightConstraint = resetToDefaultsButton.heightAnchor.constraint(equalToConstant: 24)
        resetButtonHeightConstraint?.isActive = true
        // 设置 KeyRecorder 代理
        keyRecorder.delegate = self
        // 读取设置
        syncViewWithOptions()
        // 外部通道 (CLI) 修改设置后刷新面板
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleExternalOptionsChange),
            name: .mosOptionsChangedExternally, object: nil
        )
    }

    private func configureNumericInputs() {
        scrollStepInput.configure(
            min: scrollStepSlider.minValue,
            max: scrollStepSlider.maxValue,
            scrubPerPoint: 0.025
        )
        scrollStepInput.onValueChange = { [weak self] value, isContinuous in
            self?.setScrollStep(value: value, deferCommit: isContinuous)
        }

        scrollSpeedInput.configure(
            min: scrollSpeedSlider.minValue,
            max: scrollSpeedSlider.maxValue,
            scrubPerPoint: 0.0125
        )
        scrollSpeedInput.onValueChange = { [weak self] value, isContinuous in
            self?.setScrollSpeed(value: value, deferCommit: isContinuous)
        }

        scrollDurationInput.configure(
            min: scrollDurationSlider.minValue,
            max: scrollDurationSlider.maxValue,
            scrubPerPoint: 0.01
        )
        scrollDurationInput.onValueChange = { [weak self] value, isContinuous in
            self?.setScrollDuration(value: value, deferCommit: isContinuous)
        }
    }

    @objc private func handleExternalOptionsChange() {
        cancelPendingSliderCommits()
        syncViewWithOptions()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        commitPendingSliderCommits()
        keyRecorder.stopRecording()
        currentRecordingPopup = nil
    }

    deinit {
        cancelPendingSliderCommits()
        NotificationCenter.default.removeObserver(self)
        keyRecorder.stopRecording()
    }

    override func prepare(for segue: NSStoryboardSegue, sender: Any?) {
        super.prepare(for: segue, sender: sender)
        if let smoothPopover = segue.destinationController as? ScrollSmoothDetailSettingsPopoverViewController {
            smoothPopover.currentTargetApplication = currentTargetApplication
            smoothPopover.onOptionsChanged = { [weak self] in
                self?.syncViewWithOptions()
            }
        } else if let reversePopover = segue.destinationController as? ScrollReverseDetailSettingsPopoverViewController {
            reversePopover.currentTargetApplication = currentTargetApplication
            reversePopover.onOptionsChanged = { [weak self] in
                self?.syncViewWithOptions()
            }
        }
    }
    
    // 平滑
    @IBAction func scrollSmoothClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().smooth = sender.state.rawValue != 0
        syncViewWithOptions()
    }

    // 翻转
    @IBAction func scrollReverseClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().reverse = sender.state.rawValue != 0
        syncViewWithOptions()
    }
    
    // 加速键 - 点击触发录制
    @IBAction func dashKeyButtonClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        currentRecordingPopup = sender
        keyRecorder.startRecording(from: sender, mode: .singleKey)
    }
    // 加速键 - 清除绑定
    @IBAction func dashKeyDelButtonClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().dash = nil
        syncViewWithOptions()
    }
    // 转换键 - 点击触发录制
    @IBAction func toggleKeyButtonClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        currentRecordingPopup = sender
        keyRecorder.startRecording(from: sender, mode: .singleKey)
    }
    // 转换键 - 清除绑定
    @IBAction func toggleKeyDelButtonClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().toggle = nil
        syncViewWithOptions()
    }
    // 禁用键 - 点击触发录制
    @IBAction func disableKeyButtonClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        currentRecordingPopup = sender
        keyRecorder.startRecording(from: sender, mode: .singleKey)
    }
    // 禁用键 - 清除绑定
    @IBAction func disableKeyDelButtonClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().block = nil
        syncViewWithOptions()
    }
    
    // 步长
    @IBAction func scrollStepSliderChange(_ sender: NSSlider) {
        setScrollStep(value: sender.doubleValue, deferCommit: isContinuousSliderDrag())
    }
    @IBAction func scrollStepStepperChange(_ sender: NSStepper) {
        setScrollStep(value: sender.doubleValue, deferCommit: false)
    }
    func setScrollStep(value: Double, deferCommit: Bool = false) {
        applyNumericScrollChange(
            parameter: .step,
            rawValue: value,
            slider: scrollStepSlider,
            stepper: scrollStepStepper,
            input: scrollStepInput,
            deferCommit: deferCommit
        )
    }
    
    // 速度
    @IBAction func scrollSpeedSliderChange(_ sender: NSSlider) {
        setScrollSpeed(value: sender.doubleValue, deferCommit: isContinuousSliderDrag())
    }
    @IBAction func scrollSpeedStepperChange(_ sender: NSStepper) {
        setScrollSpeed(value: sender.doubleValue, deferCommit: false)
    }
    func setScrollSpeed(value: Double, deferCommit: Bool = false) {
        applyNumericScrollChange(
            parameter: .speed,
            rawValue: value,
            slider: scrollSpeedSlider,
            stepper: scrollSpeedStepper,
            input: scrollSpeedInput,
            deferCommit: deferCommit
        )
    }
    
    // 过渡
    @IBAction func scrollDurationSliderChange(_ sender: NSSlider) {
        setScrollDuration(value: sender.doubleValue, deferCommit: isContinuousSliderDrag())
    }
    @IBAction func scrollDurationStepperChange(_ sender: NSStepper) {
        setScrollDuration(value: sender.doubleValue, deferCommit: false)
    }
    func setScrollDuration(value: Double, deferCommit: Bool = false) {
        applyNumericScrollChange(
            parameter: .duration,
            rawValue: value,
            slider: scrollDurationSlider,
            stepper: scrollDurationStepper,
            input: scrollDurationInput,
            deferCommit: deferCommit
        )
    }
    
    // 重置
    @IBAction func resetToDefaultClick(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        cancelPendingSliderCommits()
        if let target = currentTargetApplication {
            target.scroll = OPTIONS_SCROLL_DEFAULT()
        } else {
            Options.shared.scroll = OPTIONS_SCROLL_DEFAULT()
        }
        syncViewWithOptions()
    }

}

/**
 * 工具函数
 **/
extension PreferencesScrollingViewController {
    // 同步界面与设置
    func syncViewWithOptions() {
        // 是否可编辑 (仅全局与 .custom 允许编辑; .inherit / .disabled 只读)
        let isEditable = isTargetApplicationScrollEditable()
        let isDisabled = isTargetApplicationScrollDisabled()
        if !isEditable {
            cancelPendingSliderCommits()
            keyRecorder.stopRecording()
            currentRecordingPopup = nil
        }
        view.alphaValue = isDisabled ? 0.55 : 1.0
        // 滚动配置
        let scroll = getTargetApplicationScrollOptions()
        // 平滑
        scrollSmoothCheckBox.state = NSControl.StateValue(rawValue: (!isDisabled && scroll.smooth) ? 1 : 0)
        scrollSmoothCheckBox.isEnabled = isEditable
        // 翻转
        scrollReverseCheckBox.state = NSControl.StateValue(rawValue: (!isDisabled && scroll.reverse) ? 1 : 0)
        scrollReverseCheckBox.isEnabled = isEditable
        // 加速键
        updateHotkeyButton(dashKeyBindButton, delButton: dashKeyDelButton, hotkey: isDisabled ? nil : scroll.dash, enabled: isEditable)
        // 转换键
        updateHotkeyButton(toggleKeyBindButton, delButton: toggleKeyDelButton, hotkey: isDisabled ? nil : scroll.toggle, enabled: isEditable)
        // 禁用键
        updateHotkeyButton(disableKeyBindButton, delButton: disableKeyDelButton, hotkey: isDisabled ? nil : scroll.block, enabled: isEditable)
        // 步长
        syncNumericControls(slider: scrollStepSlider, stepper: scrollStepStepper, input: scrollStepInput, value: scroll.step, enabled: isEditable)
        // 速度
        syncNumericControls(slider: scrollSpeedSlider, stepper: scrollSpeedStepper, input: scrollSpeedInput, value: scroll.speed, enabled: isEditable)
        // 过渡
        syncNumericControls(slider: scrollDurationSlider, stepper: scrollDurationStepper, input: scrollDurationInput, value: scroll.duration, enabled: isEditable)
        // 更新重置按钮状态
        updateResetButtonState()
    }

    private func isContinuousSliderDrag() -> Bool {
        #if DEBUG
        if let override = isSliderDraggingProviderForTests {
            return override()
        }
        #endif
        return NSApp.currentEvent?.type == .leftMouseDragged
    }

    private var effectiveSliderCommitThrottleInterval: TimeInterval {
        #if DEBUG
        if let override = sliderCommitThrottleIntervalForTests {
            return override
        }
        #endif
        return Self.sliderCommitThrottleInterval
    }

    private func applyNumericScrollChange(
        parameter: SliderParameter,
        rawValue: Double,
        slider: NSSlider,
        stepper: NSStepper,
        input: ScrubbableNumberField,
        deferCommit: Bool
    ) {
        guard isTargetApplicationScrollEditable() else { return }
        let sanitized = ScrubbableNumberField.quantize(
            rawValue,
            min: slider.minValue,
            max: slider.maxValue,
            fractionDigits: 2
        )
        syncNumericControls(
            slider: slider,
            stepper: stepper,
            input: input,
            value: sanitized,
            enabled: true
        )
        pendingSliderCommits[parameter] = sanitized
        if deferCommit {
            scheduleThrottledSliderCommit()
        } else {
            commitPendingSliderCommits()
        }
        updateResetButtonState()
    }

    private func scheduleThrottledSliderCommit() {
        // Throttle rather than trailing-debounce so sustained drags still update live scroll feel
        // at ~8 Hz while capping UserDefaults / JSONEncoder writes during 60-120 Hz mouse drags.
        guard sliderCommitWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.commitPendingSliderCommits()
        }
        sliderCommitWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveSliderCommitThrottleInterval, execute: item)
    }

    private func cancelPendingSliderCommits() {
        sliderCommitWorkItem?.cancel()
        sliderCommitWorkItem = nil
        pendingSliderCommits.removeAll()
    }

    private func commitPendingSliderCommits() {
        sliderCommitWorkItem?.cancel()
        sliderCommitWorkItem = nil
        guard !pendingSliderCommits.isEmpty else { return }
        let commits = pendingSliderCommits
        pendingSliderCommits.removeAll()
        guard isTargetApplicationScrollEditable() else { return }
        let scrollOptions = getTargetApplicationScrollOptions()
        Options.shared.performBatchUpdate {
            if let step = commits[.step], scrollOptions.step != step {
                scrollOptions.step = step
            }
            if let speed = commits[.speed], scrollOptions.speed != speed {
                scrollOptions.speed = speed
            }
            if let duration = commits[.duration], scrollOptions.duration != duration {
                scrollOptions.duration = duration
            }
        }
    }

    private func syncNumericControls(
        slider: NSSlider,
        stepper: NSStepper,
        input: ScrubbableNumberField,
        value: Double,
        enabled: Bool
    ) {
        slider.doubleValue = value
        slider.isEnabled = enabled
        stepper.doubleValue = value
        stepper.isEnabled = enabled
        input.isEnabled = enabled
        input.setNumericValue(value)
    }

    private func scrollDiffersFromDefault(_ scroll: OPTIONS_SCROLL_DEFAULT) -> Bool {
        if pendingSliderCommits.isEmpty {
            return scroll != DefaultConfigForCompare
        }
        let d = DefaultConfigForCompare
        let effectiveStep = pendingSliderCommits[.step] ?? scroll.step
        let effectiveSpeed = pendingSliderCommits[.speed] ?? scroll.speed
        let effectiveDuration = pendingSliderCommits[.duration] ?? scroll.duration
        return !(
            scroll.smooth == d.smooth &&
            scroll.reverse == d.reverse &&
            scroll.reverseVertical == d.reverseVertical &&
            scroll.reverseHorizontal == d.reverseHorizontal &&
            scroll.dash == d.dash &&
            scroll.toggle == d.toggle &&
            scroll.block == d.block &&
            effectiveStep == d.step &&
            effectiveSpeed == d.speed &&
            effectiveDuration == d.duration &&
            scroll.deadZone == d.deadZone &&
            scroll.smoothSimTrackpad == d.smoothSimTrackpad &&
            scroll.smoothVertical == d.smoothVertical &&
            scroll.smoothHorizontal == d.smoothHorizontal &&
            scroll.durationBeforeSimTrackpadLock == d.durationBeforeSimTrackpadLock
        )
    }

    // 更新重置按钮状态与显示
    func updateResetButtonState() {
        let isEditable = isTargetApplicationScrollEditable()
        let scroll = getTargetApplicationScrollOptions()
        let shouldShowResetButton = isEditable && scrollDiffersFromDefault(scroll)
        // 状态未变时跳过动画与窗口重算 (连续拖动热路径)
        guard lastResetButtonVisible != shouldShowResetButton else { return }
        let isInitialSync = (lastResetButtonVisible == nil)
        lastResetButtonVisible = shouldShowResetButton

        if isInitialSync {
            resetToDefaultsButton.isEnabled = shouldShowResetButton
            resetToDefaultsButton.alphaValue = shouldShowResetButton ? 1.0 : 0.0
            resetButtonHeightConstraint?.constant = shouldShowResetButton ? 24 : 0
            (self.parent as? PreferencesTabViewController)?.updateWindowSize(for: self, animated: false)
            return
        }

        // 动画过渡
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = ANIMATION.duration
            context.allowsImplicitAnimation = true
            resetToDefaultsButton.animator().isEnabled = shouldShowResetButton
            resetToDefaultsButton.animator().alphaValue = shouldShowResetButton ? 1.0 : 0.0
            resetButtonHeightConstraint?.animator().constant = shouldShowResetButton ? 24 : 0
        }, completionHandler: {
            // 触发父视图窗口尺寸更新
            (self.parent as? PreferencesTabViewController)?.updateWindowSize(for: self)
        })
    }

    /// 键盘按键的完整名称映射 (仅用于 ScrollingView 按钮显示)
    private static let keyFullNames: [UInt16: String] = [
        // 修饰键
        KeyCode.commandL: "⌘ Command",
        KeyCode.commandR: "⌘ Command",
        KeyCode.optionL: "⌥ Option",
        KeyCode.optionR: "⌥ Option",
        KeyCode.shiftL: "⇧ Shift",
        KeyCode.shiftR: "⇧ Shift",
        KeyCode.controlL: "⌃ Control",
        KeyCode.controlR: "⌃ Control",
        KeyCode.fnL: "Fn",
        KeyCode.fnR: "Fn",
        // 特殊键
        49: "⎵ Space",
        51: "⌫ Delete",
        53: "⎋ Escape",
        36: "↩ Return",
        76: "↩ Return",
        48: "↹ Tab",
    ]

    /// 获取 ScrollHotkey 的完整显示名称
    /// 获取按键基础名称 (不含品牌前缀)
    private func getBaseDisplayName(for hotkey: ScrollHotkey) -> String {
        switch hotkey.type {
        case .keyboard:
            if let fullName = PreferencesScrollingViewController.keyFullNames[hotkey.code] {
                return fullName
            }
            return KeyCode.keyMap[hotkey.code] ?? "Key \(hotkey.code)"
        case .mouse:
            if LogiCenter.shared.isLogiCode(hotkey.code) {
                return (LogiCenter.shared.name(forMosCode: hotkey.code) ?? "")
            }
            return KeyCode.mouseMap[hotkey.code] ?? "🖱\(hotkey.code)"
        }
    }

    /// 获取完整显示名称 (含品牌前缀, 用于纯文本场景)
    private func getFullDisplayName(for hotkey: ScrollHotkey) -> String {
        let baseName = getBaseDisplayName(for: hotkey)
        if let brand = BrandTag.brandForCode(hotkey.code) {
            return BrandTag.prefixedName(baseName, brand: brand)
        }
        return baseName
    }

    /// 更新热键按钮的显示文本和删除按钮可见性
    private func updateHotkeyButton(_ button: NSButton?, delButton: NSButton?, hotkey: ScrollHotkey?, enabled: Bool) {
        guard let button = button else { return }

        let hasBound = hotkey != nil

        // 设置按钮标题
        if let hotkey = hotkey {
            let baseName = getBaseDisplayName(for: hotkey)
            if let brand = BrandTag.brandForCode(hotkey.code) {
                // 品牌按键: image=tag, title=名称, 左图右文
                button.image = BrandTag.createTagImage(brand: brand, fontSize: 7, height: 14, padH: 5, marginRight: 4)
                button.imagePosition = .imageLeft
                button.title = baseName
            } else {
                button.image = nil
                button.imagePosition = .noImage
                button.title = getFullDisplayName(for: hotkey)
            }
        } else {
            button.image = nil
            button.imagePosition = .noImage
            button.title = NSLocalizedString("Disabled", comment: "Hotkey disabled state")
        }

        button.isEnabled = enabled

        // 设置删除按钮可见性：仅在有绑定且启用时显示
        delButton?.alphaValue = (hasBound && enabled) ? 1.0 : 0.0
        delButton?.isEnabled = hasBound && enabled
    }
}

// MARK: - KeyRecorderDelegate
extension PreferencesScrollingViewController: KeyRecorderDelegate {
    func onEventRecorded(_ recorder: KeyRecorder, didRecordEvent event: InputEvent, isDuplicate: Bool) {
        guard isTargetApplicationScrollEditable() else {
            currentRecordingPopup = nil
            return
        }
        guard let popup = currentRecordingPopup else { return }

        let hotkey = ScrollHotkey(from: event)

        if popup === dashKeyBindButton {
            getTargetApplicationScrollOptions().dash = hotkey
        } else if popup === toggleKeyBindButton {
            getTargetApplicationScrollOptions().toggle = hotkey
        } else if popup === disableKeyBindButton {
            getTargetApplicationScrollOptions().block = hotkey
        }

        currentRecordingPopup = nil
        syncViewWithOptions()
    }
}
