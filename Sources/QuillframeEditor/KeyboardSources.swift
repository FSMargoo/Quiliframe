import AppKit
import Carbon.HIToolbox

/// What macOS reports, not a guess based on the document or an IME's last commit.
struct KeyboardSource: Equatable {
    enum Kind { case chinese, english, other }
    let id: String
    let kind: Kind
    let label: String?

    init(id: String, language: String?, ascii: Bool, layout: Bool) {
        self.id = id
        let code = language?.prefix { $0 != "-" && $0 != "_" }.lowercased()
        switch code {
        case "zh":
            label = "中"
            kind = id.hasPrefix("com.apple.inputmethod.") && !ascii && !layout ? .chinese : .other
        case "en":
            label = "A"
            kind = id.hasPrefix("com.apple.keylayout.") && ascii && layout ? .english : .other
        default:
            label = code.flatMap { (2...3).contains($0.count) && $0 != "und" ? $0.uppercased() : nil }
            kind = .other
        }
    }
}

@MainActor
protocol KeyboardSources: AnyObject {
    func current() -> KeyboardSource?
    func englishLayout() -> KeyboardSource?
    func select(_ source: KeyboardSource, replacing current: KeyboardSource) -> Bool
}

@MainActor
final class SystemKeyboardSources: KeyboardSources {
    weak var editor: NSTextView?

    private func property<T>(_ key: CFString, of source: TISInputSource) -> T? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue() as? T
    }

    private func describe(_ source: TISInputSource) -> KeyboardSource? {
        guard let id: String = property(kTISPropertyInputSourceID, of: source),
              let type: String = property(kTISPropertyInputSourceType, of: source),
              let ascii: Bool = property(kTISPropertyInputSourceIsASCIICapable, of: source),
              property(kTISPropertyInputSourceIsSelectCapable, of: source) == true,
              property(kTISPropertyInputSourceIsEnabled, of: source) == true else { return nil }
        let languages: [String]? = property(kTISPropertyInputSourceLanguages, of: source)
        return KeyboardSource(id: id, language: languages?.first, ascii: ascii, layout: type == kTISTypeKeyboardLayout as String)
    }

    func current() -> KeyboardSource? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return describe(source)
    }

    func englishLayout() -> KeyboardSource? {
        guard let ids = editor?.inputContext?.keyboardInputSources else { return nil }
        if let recent = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let source = describe(recent), source.kind == .english, ids.contains(source.id) { return source }
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String]
        guard let layouts = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource]
        else { return nil }
        return layouts.compactMap(describe).first { $0.kind == .english && ids.contains($0.id) }
    }

    func select(_ source: KeyboardSource, replacing current: KeyboardSource) -> Bool {
        // Never enable a layout or change the system on behalf of an inactive/hidden editor.
        guard NSApp.isActive, let editor, let window = editor.window, window.isVisible, window.isKeyWindow,
              window.firstResponder === editor, !editor.hasMarkedText(),
              let context = editor.inputContext, context === NSTextInputContext.current,
              context.selectedKeyboardInputSource == current.id,
              context.keyboardInputSources?.contains(source.id) == true else { return false }
        context.selectedKeyboardInputSource = source.id
        return true
    }
}

/// One excursion into math/code owns at most one switch. Notifications may be delayed or
/// repeated: always compare the actual selection, never the notification's order.
@MainActor
final class InputSourceSession {
    private let keyboard: KeyboardSources
    private var inside = false
    private var change: (original: KeyboardSource, target: KeyboardSource)?
    private(set) var source: KeyboardSource?

    init(keyboard: KeyboardSources) { self.keyboard = keyboard }

    func observe() {
        let previous = source
        source = keyboard.current()
        if let change, source != change.target, previous == change.target || source != change.original {
            self.change = nil // The user took over, including switching back manually.
        }
    }

    func update(wantsEnglish: Bool) {
        guard inside != wantsEnglish else { return }
        inside = wantsEnglish
        observe()
        if wantsEnglish {
            guard let source, source.kind == .chinese, let target = keyboard.englishLayout(), target.kind == .english else { return }
            change = (source, target)
            if !keyboard.select(target, replacing: source) { change = nil }
        } else {
            guard let change else { return }
            self.change = nil
            guard source == change.target else { return }
            _ = keyboard.select(change.original, replacing: change.target)
        }
        observe()
    }

    func end(restore: Bool) {
        if restore { update(wantsEnglish: false) }
        change = nil
        source = nil
        inside = false
    }
}
