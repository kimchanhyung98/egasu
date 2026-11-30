import Carbon
import Foundation

/// ⌘ 단축키를 입력하는 키. 배열에 해당 문자를 입력하는 키가 없으면 U.S. 물리 위치 사용.
struct CommandShortcutKeys: Equatable, Sendable {
    var undo: UInt16
    var settings: UInt16

    /// U.S. 배열의 Z·쉼표 위치.
    static let physical = CommandShortcutKeys(undo: 6, settings: 43)
}

/// ⌘ 단축키를 물리 키 위치가 아닌 현재 키 배열의 문자로 해석.
enum KeyboardLayoutCharacters {
    /// 숫자 키패드 — 일부 배열의 키패드 쉼표가 본 쉼표 키와 중복되지 않도록 제외.
    private static let keypadKeyCodes: Set<UInt16> = [
        65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92, 95
    ]

    /// 키 배열 데이터에서 ⌘와 함께 누른 키의 문자. 배열에 ⌘ 전용 대응이 있으면 그 문자 사용.
    static func commandCharacter(keyCode: UInt16, layoutData: Data, keyboardType: UInt32) -> String? {
        layoutData.withUnsafeBytes { buffer -> String? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeyState: UInt32 = 0
            var characters = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layout, keyCode, UInt16(kUCKeyActionDown), UInt32((cmdKey >> 8) & 0xFF), keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: characters, count: length).lowercased()
        }
    }

    /// 배열에서 ⌘와 함께 `z`·`,`를 입력하는 키. 해당 문자를 입력하는 키가 없는 배열은 물리 위치로 대체.
    static func shortcutKeys(layoutData: Data, keyboardType: UInt32 = UInt32(LMGetKbdType())) -> CommandShortcutKeys {
        func key(producing character: String, fallback: UInt16) -> UInt16 {
            (0..<128).lazy.map(UInt16.init).first {
                !keypadKeyCodes.contains($0)
                    && commandCharacter(keyCode: $0, layoutData: layoutData, keyboardType: keyboardType) == character
            } ?? fallback
        }
        return CommandShortcutKeys(
            undo: key(producing: "z", fallback: CommandShortcutKeys.physical.undo),
            settings: key(producing: ",", fallback: CommandShortcutKeys.physical.settings))
    }

    /// 현재 키 배열, ASCII 입력 배열 순서로 조회. 한글 입력기 등은 입력기가 쓰는 키 배열 사용.
    @MainActor
    static func currentShortcutKeys() -> CommandShortcutKeys {
        let sources: [() -> Unmanaged<TISInputSource>?] = [
            TISCopyCurrentKeyboardLayoutInputSource, TISCopyCurrentASCIICapableKeyboardLayoutInputSource
        ]
        for copySource in sources {
            guard let source = copySource()?.takeRetainedValue(),
                let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
            else { continue }
            return shortcutKeys(layoutData: Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data)
        }
        return .physical
    }
}
