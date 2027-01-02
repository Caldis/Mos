import Cocoa
import QuartzCore

struct DockGridPolicy {
    let pagedLaunchpad: Bool

    init(version: OperatingSystemVersion) {
        pagedLaunchpad = version.majorVersion < 26
    }

    var notifications: [String] {
        if pagedLaunchpad {
            return [kAXFocusedUIElementChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification]
        }
        return [kAXFocusedUIElementChangedNotification]
    }

    func scrollArea<Element: Equatable>(
        focus: Element?, parent: (Element) -> Element?, role: (Element) -> String?,
        subrole: (Element) -> String?, dockChildren: () -> [Element]?
    ) -> Element? {
        guard let grid = focus, role(grid) == "AXGrid",
              let area = parent(grid), role(area) == kAXScrollAreaRole,
              let group = parent(area), role(group) == kAXGroupRole,
              let item = parent(group), role(item) == kAXDockItemRole,
              subrole(item) == kAXFolderDockItemSubrole else { return nil }
        if pagedLaunchpad {
            // Launchpad shares Dock's process. A second top-level surface can
            // appear before the old folder loses focus during a transition.
            guard let list = parent(item), role(list) == kAXListRole,
                  let children = dockChildren(), children.count == 1, children.first == list else { return nil }
        }
        return area
    }
}

/// A single off-main query budget includes all elements of the candidate process.
final class ScrollSceneProbe {
    private let root: AXUIElement
    private let deadline = CACurrentMediaTime() + 0.1
    private(set) var failed = false

    init(pid: pid_t) {
        root = AXUIElementCreateApplication(pid)
    }

    private func read(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        let remaining = deadline - CACurrentMediaTime()
        guard !failed, remaining > 0,
              AXUIElementSetMessagingTimeout(element, Float(remaining)) == .success else {
            failed = true
            return nil
        }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if result == .cannotComplete || result == .apiDisabled || CACurrentMediaTime() > deadline {
            failed = true
        }
        return result == .success ? value : nil
    }

    private func child(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = read(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func frame(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = read(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              let s = read(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    func dockGrid(_ policy: DockGridPolicy) -> CGRect? {
        let area = policy.scrollArea(
            focus: child(root, kAXFocusedUIElementAttribute),
            parent: { child($0, kAXParentAttribute) },
            role: { read($0, kAXRoleAttribute) as? String },
            subrole: { read($0, kAXSubroleAttribute) as? String },
            dockChildren: { read(root, kAXChildrenAttribute) as? [AXUIElement] }
        )
        return area.flatMap(frame)
    }

    // Session events still carry the foreground PID. Resolve a single underlying
    // content window at capture entry, before any wheel reaches the overlay.
    func underlyingPID(in bounds: CGRect, excluding owner: pid_t) -> pid_t? {
        guard !failed, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                               kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != owner,
                  let info = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: info as CFDictionary),
                  frame.intersects(bounds) else { continue }
            return frame.contains(bounds) ? pid : nil
        }
        return nil
    }

    func capture() -> ScrollCaptureEvidence? {
        guard let windows = read(root, kAXWindowsAttribute) as? [AXUIElement], windows.count <= 16 else { return nil }
        var candidate: ScrollCaptureEvidence?
        for window in windows where read(window, kAXIdentifierAttribute) as? String == "Annotation" {
            guard let fields = read(window, kAXChildrenAttribute) as? [AXUIElement], fields.count <= 32 else { continue }
            var evidence = ScrollCaptureEvidence(window: frame(window))
            for field in fields {
                switch read(field, kAXRoleAttribute) as? String {
                case kAXTextAreaRole:
                    switch read(field, kAXIdentifierAttribute) as? String {
                    case "IndicatorFieldWidth": evidence.width = (read(field, kAXValueAttribute) as? String).flatMap(Double.init)
                    case "IndicatorFieldHeight": evidence.height = (read(field, kAXValueAttribute) as? String).flatMap(Double.init)
                    default: break
                    }
                case kAXStaticTextRole:
                    if let text = read(field, kAXValueAttribute) as? String, text.contains("↕") {
                        evidence.progress = text
                    }
                case kAXButtonRole:
                    guard evidence.startButton == nil else { return nil }
                    evidence.startButton = frame(field)
                default: break
                }
            }
            if evidence.progress != nil {
                guard candidate == nil else { return nil }
                candidate = evidence
            }
        }
        return candidate
    }
}
