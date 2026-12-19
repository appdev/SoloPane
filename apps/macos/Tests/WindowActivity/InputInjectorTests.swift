import AppKit
import XCTest
@testable import OpenUUApp

final class InputInjectorTests: XCTestCase {
    private let source = CGEventSource(stateID: .privateState)
    private let stale: CGEventFlags = [.maskNumericPad, .maskSecondaryFn, .maskAlphaShift,
                                       CGEventFlags(rawValue: 0x2054)] // right Control, Shift, Command, Option

    func testShortcutAndModifierEdgesRebuildLeftDeviceFlags() throws {
        for down in [true, false] {
            for code: CGKeyCode in [0, 6, 7, 8, 9, 13, 55] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down))
                if code == 55 { event.type = .flagsChanged }
                event.flags.formUnion(stale)
                let held = code != 55 || down
                InputInjector.applyModifierFlags(held ? .maskCommand : [], to: event)
                XCTAssertEqual(event.flags.rawValue, held ? 0x100008 : 0, "code=\(code) down=\(down)")
                InputInjector.applyModifierFlags([], to: event)
                XCTAssertTrue(event.flags.isEmpty)
            }
        }
    }

    func testTextEscapeAndPointerEventsDiscardInheritedFlags() throws {
        for down in [true, false] {
            let text = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down))
            var units = Array("输入".utf16)
            text.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            let escape = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: down))
            let mouse = try XCTUnwrap(CGEvent(mouseEventSource: source, mouseType: down ? .leftMouseDown : .leftMouseUp,
                                              mouseCursorPosition: .zero, mouseButton: .left))
            let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                               wheel1: 1, wheel2: 0, wheel3: 0))
            for event in [text, escape, mouse, scroll] {
                event.flags = stale.union(.maskCommand)
                InputInjector.applyModifierFlags(stale, to: event)
                XCTAssertTrue(event.flags.isEmpty)
            }
            InputInjector.applyModifierFlags(.maskShift, to: mouse)
            XCTAssertEqual(mouse.flags.rawValue, 0x20002)
        }
    }

    func testSpecialKeysKeepOnlyTheirNativeFlagsWithModifiers() throws {
        let cases: [(CGKeyCode, CGEventFlags)] = [
            (123, [.maskSecondaryFn, .maskNumericPad]), (126, [.maskSecondaryFn, .maskNumericPad]),
            (115, .maskSecondaryFn), (117, .maskSecondaryFn), (121, .maskSecondaryFn),
            (122, .maskSecondaryFn), (96, .maskSecondaryFn), (82, .maskNumericPad), (67, .maskNumericPad)
        ]
        for (code, intrinsic) in cases {
            for down in [true, false] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down))
                InputInjector.applyModifierFlags([], to: event)
                XCTAssertEqual(event.flags, intrinsic)
                event.flags.formUnion(stale)
                InputInjector.applyModifierFlags([.maskCommand, .maskControl, .maskAlternate, .maskShift], to: event)
                XCTAssertEqual(event.flags.rawValue, intrinsic.rawValue | 0x1e002b, "code=\(code) down=\(down)")
            }
        }
    }

    func testSessionAndSilentRouting() {
        func route(_ code: CGKeyCode, _ flags: CGEventFlags, escape: Bool = false) -> (target: InputInjector.EventTarget, system: Bool, clipboard: Bool) {
            InputInjector.keyRoute(keyCode: code, flags: flags, silentPID: 42, escapeNeedsSession: escape)
        }
        for code: CGKeyCode in [48, 49] {
            XCTAssertTrue(route(code, .maskCommand).system)
            XCTAssertEqual(route(code, [.maskCommand, .maskShift]).target, .tap(.cgSessionEventTap))
            XCTAssertEqual(route(code, []).target, .process(42))
        }
        XCTAssertTrue(route(126, .maskControl).system)
        XCTAssertTrue(route(20, [.maskShift, .maskCommand]).system)
        XCTAssertFalse(route(20, .maskCommand).system)
        XCTAssertFalse(route(8, .maskCommand).system)
        XCTAssertTrue(route(8, .maskCommand).clipboard)
        XCTAssertEqual(route(8, .maskCommand).target, .tap(.cgSessionEventTap))
        XCTAssertEqual(route(7, .maskControl).target, .tap(.cgSessionEventTap))
        XCTAssertEqual(route(53, [], escape: true).target, .tap(.cgSessionEventTap))
        XCTAssertEqual(route(53, []).target, .process(42))
        XCTAssertEqual(route(123, .maskShift).target, .process(42))
        XCTAssertEqual(InputInjector.keyRoute(keyCode: 123, flags: [], silentPID: nil, escapeNeedsSession: false).target,
                       .tap(.cgSessionEventTap))
    }

    func testLocalizedSystemOverlaysAndVisibleWindows() {
        func overlay(_ id: String?, _ owner: String?, width: CGFloat = 500, height: CGFloat = 400) -> Bool {
            InputInjector.isSystemOverlay(bundleID: id, owner: owner, size: CGSize(width: width, height: height))
        }
        XCTAssertTrue(overlay("com.apple.dock", "程序坞"))
        XCTAssertTrue(overlay("com.apple.dock", nil))
        XCTAssertTrue(overlay(nil, "Dock"))
        XCTAssertTrue(overlay("com.apple.notificationcenterui", "通知中心"))
        XCTAssertTrue(overlay("com.apple.controlcenter", "控制中心"))
        XCTAssertTrue(overlay(nil, "Window Server"))
        XCTAssertTrue(overlay(nil, "WindowServer"))
        XCTAssertFalse(overlay("com.apple.dock", "程序坞", width: 499))
        XCTAssertFalse(overlay(nil, "Dock", height: 399))
        XCTAssertFalse(overlay("com.example.editor", "Dock"))
        XCTAssertFalse(overlay("com.example.editor", "Editor"))
        XCTAssertFalse(overlay(nil, nil))
    }

    @MainActor
    func testCopyAndCutMatchAppKitMenu() async throws {
        _ = NSApplication.shared
        let menu = NSMenu(title: "Edit")
        let receiver = MenuReceiver()
        for (code, key, title) in [(8, "c", "Copy"), (7, "x", "Cut")] {
            let item = menu.addItem(withTitle: title, action: #selector(MenuReceiver.record(_:)), keyEquivalent: key)
            item.target = receiver
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true))
            event.flags = CGEventFlags(rawValue: 0x20b00008)
            XCTAssertFalse(menu.performKeyEquivalent(with: try XCTUnwrap(NSEvent(cgEvent: event))))
            InputInjector.applyModifierFlags(.maskCommand, to: event)
            XCTAssertTrue(menu.performKeyEquivalent(with: try XCTUnwrap(NSEvent(cgEvent: event))))
            XCTAssertEqual(receiver.lastTitle, title)
        }
    }
}

@MainActor
private final class MenuReceiver: NSObject {
    var lastTitle: String?
    @objc func record(_ sender: NSMenuItem) { lastTitle = sender.title }
}
