import AppKit
import Carbon
import XCTest
@testable import Egasu

final class PopoverShortcutTests: XCTestCase {
    func testCommandShortcutsUseTheLayoutKeys() {
        // 독일어: Z 표시 키는 16, 물리 Z 자리(6)는 Y 입력.
        let german = CommandShortcutKeys(undo: 16, settings: 43)
        XCTAssertEqual(shortcut(16, [.command], german), .undo)
        XCTAssertNil(shortcut(6, [.command], german))
        // 프랑스어: Z 표시 키는 13, 쉼표는 46, 물리 Z·쉼표 자리는 W·세미콜론 입력.
        let french = CommandShortcutKeys(undo: 13, settings: 46)
        XCTAssertEqual(shortcut(13, [.command], french), .undo)
        XCTAssertNil(shortcut(6, [.command], french))
        XCTAssertEqual(shortcut(46, [.command], french), .settings)
        XCTAssertNil(shortcut(43, [.command], french))
    }

    func testModifierAndNavigationRulesStayTheSame() {
        XCTAssertEqual(shortcut(6, [.command], .physical), .undo)
        XCTAssertEqual(shortcut(43, [.command], .physical), .settings)
        XCTAssertNil(shortcut(6, [.command, .shift], .physical))
        XCTAssertNil(shortcut(6, [], .physical))
        XCTAssertNil(shortcut(43, [.command, .option], .physical))
        XCTAssertEqual(shortcut(53, [], .physical), .escape)
        XCTAssertEqual(shortcut(53, [.command], .physical), .escape)
        XCTAssertEqual(shortcut(36, [], .physical), .returnKey)
        XCTAssertNil(shortcut(36, [.command], .physical))
        XCTAssertNil(shortcut(15, [.command], .physical))
    }

    func testSystemLayoutsResolveOneKeyForEachShortcut() throws {
        let cases: [(layout: String, undo: UInt16, settings: UInt16)] = [
            ("US", 6, 43),
            ("German", 16, 43),
            ("French", 13, 46),
            ("Dvorak", 44, 13),
            ("DVORAK-QWERTYCMD", 6, 43),
            ("Russian", 6, 43),
            ("2SetHangul", 6, 43),
            // 키패드 쉼표(95)는 제외.
            ("LatinAmerican", 6, 43),
            // ⌘와 함께 누를 때 dead key인 43 대신 실제 쉼표 키(42).
            ("Kurdish-Kurmanji", 6, 42),
            // 쉼표·Z를 입력하는 키가 없는 배열은 물리 위치 유지.
            ("Azeri", 6, 43),
            ("UmeSami", 6, 43)
        ]
        for (layout, undo, settings) in cases {
            let id = "com.apple.keylayout.\(layout)"
            let data = try XCTUnwrap(layoutData(id), id)
            XCTAssertEqual(
                KeyboardLayoutCharacters.shortcutKeys(layoutData: data),
                CommandShortcutKeys(undo: undo, settings: settings),
                id)
        }
    }

    private func shortcut(
        _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, _ keys: CommandShortcutKeys
    ) -> PopoverKeyReader.Shortcut? {
        PopoverKeyReader.shortcut(keyCode: keyCode, modifiers: modifiers, commandKeys: keys)
    }

    private func layoutData(_ id: String) -> Data? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
            let source = sources.first,
            let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    }
}
