import XCTest
import IOKit.hidsystem
@testable import Mos_Debug

/// Media category: system media keys (same events as the keyboard's media keys).
final class MediaActionTests: XCTestCase {

    private let expectedKeyTypes: [(identifier: String, keyType: Int32)] = [
        ("mediaPlayPause", NX_KEYTYPE_PLAY),
        ("mediaPreviousTrack", NX_KEYTYPE_REWIND),
        ("mediaNextTrack", NX_KEYTYPE_FAST),
        ("volumeUp", NX_KEYTYPE_SOUND_UP),
        ("volumeDown", NX_KEYTYPE_SOUND_DOWN),
    ]

    private var posted: [Int32] = []

    override func setUp() {
        super.setUp()
        posted = []
        ShortcutExecutor.shared.testingMediaKeyObserver = { [weak self] in self?.posted.append($0) }
        Options.shared.buttons.binding = []
        ButtonUtils.shared.invalidateCache()
        InputProcessor.shared.clearActiveBindings()
    }

    override func tearDown() {
        InputProcessor.shared.clearActiveBindings()
        ShortcutExecutor.shared.testingMediaKeyObserver = nil
        Options.shared.buttons.binding = []
        ButtonUtils.shared.invalidateCache()
        super.tearDown()
    }

    func test_mediaIdentifiersResolveToTriggerMediaKeys() {
        for (identifier, keyType) in expectedKeyTypes {
            guard case let .mediaKey(resolvedType)? = ShortcutExecutor.shared.resolveAction(named: identifier) else {
                return XCTFail("\(identifier) should resolve to a media key")
            }
            XCTAssertEqual(resolvedType, keyType, identifier)
            XCTAssertEqual(ShortcutExecutor.shared.resolveAction(named: identifier)?.executionMode, .trigger, identifier)
        }
    }

    func test_mediaKeyIsPostedOnceOnDownAndNotOnUp() throws {
        let action = try XCTUnwrap(ShortcutExecutor.shared.resolveAction(named: "mediaPlayPause"))
        ShortcutExecutor.shared.execute(action: action, phase: .down)
        ShortcutExecutor.shared.execute(action: action, phase: .up)
        XCTAssertEqual(posted, [NX_KEYTYPE_PLAY])
    }

    func test_mediaCategoryListsActionsInMenuOrder() throws {
        let category = try XCTUnwrap(SystemShortcut.shortcutsByCategory.first { $0.category == "categoryMedia" })
        XCTAssertEqual(category.shortcuts.map(\.identifier), expectedKeyTypes.map(\.identifier))
        XCTAssertNotEqual(SystemShortcut.localizedCategoryName("categoryMedia"), "categoryMedia")
        for shortcut in category.shortcuts {
            XCTAssertNotEqual(shortcut.localizedName, shortcut.identifier, "\(shortcut.identifier) needs a localized name")
            XCTAssertEqual(SystemShortcut.getShortcut(named: shortcut.identifier)?.identifier, shortcut.identifier,
                           "\(shortcut.identifier) must be resolvable by name for saved bindings")
        }
    }

    /// Shortcut equality is (code, modifiers); a collision would make the menu select the wrong item.
    func test_mediaShortcutsDoNotCollideWithOtherShortcuts() {
        let mediaIdentifiers = Set(expectedKeyTypes.map(\.identifier))
        for (identifier, media) in SystemShortcut.allShortcuts where mediaIdentifiers.contains(identifier) {
            for (otherIdentifier, other) in SystemShortcut.allShortcuts where otherIdentifier != identifier {
                XCTAssertNotEqual(media, other, "\(identifier) collides with \(otherIdentifier)")
            }
        }
    }

    func test_sideButtonBindingPostsMediaKeyEndToEnd() throws {
        let trigger = RecordedEvent(type: .mouse, code: 3, modifiers: 0, displayComponents: [], deviceFilter: nil)
        Options.shared.buttons.binding = [
            ButtonBinding(triggerEvent: trigger, systemShortcutName: "volumeUp", isEnabled: true)
        ]
        ButtonUtils.shared.invalidateCache()
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                              mouseCursorPosition: .zero, mouseButton: .center))
            event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
            event.setIntegerValueField(.mouseEventNumber, value: 7)
            XCTAssertEqual(InputProcessor.shared.process(InputEvent(fromCGEvent: event)), .consumed)
        }
        XCTAssertEqual(posted, [NX_KEYTYPE_SOUND_UP])
    }
}
