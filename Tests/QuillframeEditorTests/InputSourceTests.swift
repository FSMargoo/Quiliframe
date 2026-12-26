import AppKit
import Testing
@testable import QuillframeEditor

@MainActor
final class TestKeyboard: KeyboardSources {
    static let pinyin = KeyboardSource(id: "com.apple.inputmethod.SCIM.ITABC", language: "zh-Hans", ascii: false, layout: false)
    static let abc = KeyboardSource(id: "com.apple.keylayout.ABC", language: "en", ascii: true, layout: true)
    static let us = KeyboardSource(id: "com.apple.keylayout.US", language: "en-US", ascii: true, layout: true)
    var selected: KeyboardSource? = TestKeyboard.pinyin
    var layout: KeyboardSource? = TestKeyboard.abc
    var requests: [KeyboardSource] = []
    var delayed = false
    var fails = false
    var reads = 0
    func current() -> KeyboardSource? { reads += 1; return selected }
    func englishLayout() -> KeyboardSource? { layout }
    func select(_ source: KeyboardSource, replacing current: KeyboardSource) -> Bool {
        requests.append(source)
        guard !fails, selected == current else { return false }
        if !delayed { selected = source }
        return true
    }
}

@MainActor
struct InputSourceTests {
    @Test func automaticSwitchOnlyBorrowsTheOriginalSourceOnce() {
        let keyboard = TestKeyboard()
        let traditional = KeyboardSource(id: "com.apple.inputmethod.TCIM.Zhuyin", language: "zh_Hant", ascii: false, layout: false)
        keyboard.selected = traditional
        let session = InputSourceSession(keyboard: keyboard)
        session.update(wantsEnglish: true)
        session.observe()
        let reads = keyboard.reads
        for _ in 0..<500 { session.update(wantsEnglish: true) }
        #expect(keyboard.reads == reads)
        #expect(session.source?.label == "A")
        session.update(wantsEnglish: false)
        session.end(restore: true)
        #expect(keyboard.requests == [TestKeyboard.abc, traditional])
        #expect(keyboard.selected == traditional)
    }

    @Test func manualChoiceWinsEvenWithRepeatedOrDelayedNotifications() {
        for userChoice in [TestKeyboard.pinyin, TestKeyboard.us] {
            let keyboard = TestKeyboard()
            keyboard.delayed = true
            let session = InputSourceSession(keyboard: keyboard)
            session.update(wantsEnglish: true)
            session.observe()
            #expect(session.source == TestKeyboard.pinyin)
            keyboard.selected = TestKeyboard.abc
            session.observe()
            session.observe()
            keyboard.selected = userChoice
            session.observe()
            session.update(wantsEnglish: true)
            #expect(keyboard.selected == userChoice)
            // Even a second manual switch back to ABC must not resurrect the old restore.
            keyboard.selected = TestKeyboard.abc
            session.observe()
            session.update(wantsEnglish: false)
            #expect(keyboard.requests == [TestKeyboard.abc])
        }
    }

    @Test func unknownSourcesUnavailableTargetsFailuresAndDeactivationAreSafe() {
        let thirdParty = KeyboardSource(id: "custom.ime", language: "zh-Hans", ascii: false, layout: false)
        let german = KeyboardSource(id: "com.apple.keylayout.German", language: "de", ascii: true, layout: true)
        #expect(thirdParty.label == "中" && german.label == "DE")
        #expect(KeyboardSource(id: "custom", language: nil, ascii: true, layout: true).label == nil)
        for start in [nil, TestKeyboard.abc, thirdParty, german] {
            let keyboard = TestKeyboard()
            keyboard.selected = start
            let session = InputSourceSession(keyboard: keyboard)
            session.update(wantsEnglish: true)
            session.end(restore: true)
            #expect(keyboard.requests.isEmpty)
        }
        let keyboard = TestKeyboard()
        let session = InputSourceSession(keyboard: keyboard)
        for target in [nil, german] {
            keyboard.layout = target
            session.update(wantsEnglish: true)
            session.end(restore: true)
        }
        #expect(keyboard.requests.isEmpty)
        keyboard.layout = TestKeyboard.abc
        keyboard.fails = true
        session.update(wantsEnglish: true)
        session.update(wantsEnglish: true)
        session.end(restore: true)
        #expect(keyboard.requests.count == 1 && keyboard.selected == TestKeyboard.pinyin)
        keyboard.fails = false
        session.update(wantsEnglish: true)
        session.end(restore: false)
        session.update(wantsEnglish: false)
        #expect(keyboard.requests.count == 2 && keyboard.selected == TestKeyboard.abc)
    }

    @Test func inputContextKeepsContentBlocksAndLiteralsSeparateFromCode() {
        var syntax = IncrementalSyntax()
        for (prefix, expected): (String, TypstLexer.InputScope) in [
            ("中文#", .code), ("#let x = ", .code), ("#text(\n  size: ", .code), ("#f(1)", .prose),
            ("#let a = \"", .prose), ("#let a = [", .prose), ("#f[普通文字]", .prose),
            ("#text[中文 $ x ", .math), ("$ x \\", .math), ("$#f(", .code), ("$#f()", .math),
            ("$#f[中文", .prose), ("$ #text[内] ", .math), ("$ \"文字", .prose), ("$ // ", .prose),
            ("\\#", .prose), ("\\$", .prose), ("// #", .prose), ("`#", .prose), ("https://example.org/#", .prose),
            ("/*$\n*/ 说明\n$\n", .math), ("#let ax = $x$", .code), ("#let ax = $x$;", .prose)
        ] {
            _ = syntax.reset(in: prefix as NSString)
            #expect(syntax.inputSite(in: prefix as NSString, at: prefix.utf16.count)?.scope == expected, "Context at \(prefix.debugDescription)")
        }
    }
}
