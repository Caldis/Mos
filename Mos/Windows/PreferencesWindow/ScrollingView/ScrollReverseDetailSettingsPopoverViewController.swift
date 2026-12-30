import Cocoa

class ScrollReverseDetailSettingsPopoverViewController: AdaptivePopover, ScrollOptionsContextProviding {

    @IBOutlet weak var verticalReverseCheckBox: NSButton?
    @IBOutlet weak var horizontalReverseCheckBox: NSButton?

    var currentTargetApplication: Application?
    var onOptionsChanged: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        syncViewWithOptions()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        syncViewWithOptions()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updatePreferredContentSize()
    }

    @IBAction func verticalReverseToggle(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().reverseVertical = sender.state == .on
        syncViewWithOptions()
        onOptionsChanged?()
    }

    @IBAction func horizontalReverseToggle(_ sender: NSButton) {
        guard isTargetApplicationScrollEditable() else { return }
        getTargetApplicationScrollOptions().reverseHorizontal = sender.state == .on
        syncViewWithOptions()
        onOptionsChanged?()
    }

    private func syncViewWithOptions() {
        let scroll = getTargetApplicationScrollOptions()
        updateReverseDependentControl(verticalReverseCheckBox, isOn: scroll.reverseVertical)
        updateReverseDependentControl(horizontalReverseCheckBox, isOn: scroll.reverseHorizontal)
    }
}
