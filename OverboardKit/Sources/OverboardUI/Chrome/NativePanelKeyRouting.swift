import AppKit
import OverboardCore

enum PanelKeyFocus: Equatable {
    case results, search(hasText: Bool), palette, editor, dialog, markedText, control
}

enum NativePanelKeyRouting {
    static func modifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection([.command, .shift, .option, .control])
    }

    static func focus(in window: NSWindow) -> PanelKeyFocus {
        if window.attachedSheet != nil || NSApp?.modalWindow != nil {
            return .dialog
        }
        if let editor = window.firstResponder as? NSTextView {
            if editor.hasMarkedText() {
                return .markedText
            }
            if !editor.isFieldEditor {
                return .editor
            }
            return .search(hasText: !editor.string.isEmpty)
        }
        if window.firstResponder is NSControl {
            return .control
        }
        return .results
    }

    /// Whether the panel's key monitor leaves this key to AppKit: text
    /// editing, IME composition, sheets and focused controls always win. Tab
    /// moves focus natively unless the host passes `allowsTabCycling` (the
    /// launcher's scope bar), and then only plain Tab and ⇧Tab from the search
    /// field or the results.
    static func shouldDefer(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, focus: PanelKeyFocus, allowsTabCycling: Bool = false
    ) -> Bool {
        switch focus {
        case .editor, .dialog, .markedText, .control: return true
        case .search(hasText: true) where keyCode == KeyCode.leftArrow.rawValue
            || keyCode == KeyCode.rightArrow.rawValue: return true
        default: break
        }
        let isChord = !Self.modifiers(modifiers).subtracting(.shift).isEmpty
        switch KeyCode(rawValue: keyCode) {
        case .tab: return !allowsTabCycling || isChord || focus == .palette
        case .leftArrow, .rightArrow, .upArrow, .downArrow: return isChord
        default: return false
        }
    }
}
