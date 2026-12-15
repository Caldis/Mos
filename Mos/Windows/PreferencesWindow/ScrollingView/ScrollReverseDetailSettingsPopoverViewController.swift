import Cocoa

class ScrollReverseDetailSettingsPopoverViewController: AdaptivePopover, ScrollOptionsContextProviding {

    @IBOutlet weak var verticalReverseCheckBox: NSButton?
    @IBOutlet weak var horizontalReverseCheckBox: NSButton?
    @IBOutlet private var horizontalBottom: NSLayoutConstraint!
    private lazy var localOnly = NSButton(
        checkboxWithTitle: NSLocalizedString("Reverse local mouse only", comment: "Limit scroll reversal to local mouse input"),
        target: self, action: #selector(toggleLocalOnly(_:))
    )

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

    override func updatePreferredContentSize() {
        preferredContentSize = view.fittingSize
    }

    @objc private func toggleLocalOnly(_ sender: NSButton) {
        Options.shared.general.reverseLocalMouseOnly = sender.state == .on
        onOptionsChanged?()
    }

    @IBAction func verticalReverseToggle(_ sender: NSButton) {
        getTargetApplicationScrollOptions().reverseVertical = sender.state == .on
        syncViewWithOptions()
        onOptionsChanged?()
    }

    @IBAction func horizontalReverseToggle(_ sender: NSButton) {
        getTargetApplicationScrollOptions().reverseHorizontal = sender.state == .on
        syncViewWithOptions()
        onOptionsChanged?()
    }

    private func syncViewWithOptions() {
        let scroll = getTargetApplicationScrollOptions()
        updateReverseDependentControl(verticalReverseCheckBox, isOn: scroll.reverseVertical)
        updateReverseDependentControl(horizontalReverseCheckBox, isOn: scroll.reverseHorizontal)
        if currentTargetApplication == nil, let horizontal = horizontalReverseCheckBox {
            if localOnly.superview == nil {
                horizontalBottom.isActive = false
                localOnly.controlSize = .small
                localOnly.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                localOnly.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(localOnly)
                NSLayoutConstraint.activate([
                    localOnly.topAnchor.constraint(equalTo: horizontal.bottomAnchor, constant: 10),
                    localOnly.leadingAnchor.constraint(equalTo: horizontal.leadingAnchor),
                    localOnly.trailingAnchor.constraint(equalTo: horizontal.trailingAnchor),
                    view.bottomAnchor.constraint(equalTo: localOnly.bottomAnchor, constant: 20),
                ])
            }
            localOnly.state = Options.shared.general.reverseLocalMouseOnly ? .on : .off
        } else {
            localOnly.removeFromSuperview()
            horizontalBottom.isActive = true
        }
        updatePreferredContentSize()
    }
}
