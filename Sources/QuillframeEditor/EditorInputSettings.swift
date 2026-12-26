import AppKit

public struct EditorInputSettings: Codable, Equatable, Sendable {
    public enum Indicator: String, Codable, CaseIterable, Sendable { case automatic, always, off }

    public var indicator: Indicator = .automatic
    public var smartDelimiters = true
    public var smartPunctuation = true
    public var switchSources = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        indicator = (try? values.decode(Indicator.self, forKey: .indicator)) ?? indicator
        smartDelimiters = (try? values.decode(Bool.self, forKey: .smartDelimiters)) ?? smartDelimiters
        smartPunctuation = (try? values.decode(Bool.self, forKey: .smartPunctuation)) ?? smartPunctuation
        switchSources = (try? values.decode(Bool.self, forKey: .switchSources)) ?? switchSources
    }

    // Interpret only the initiating key, never text arriving through NSTextInputClient. The
    // event can still be ASCII when a Chinese input method would later commit full-width text.
    @MainActor
    func replacement(for event: NSEvent, at site: @autoclosure () -> TypstLexer.PairingSite?) -> String? {
        let flags = event.modifierFlags.intersection([.shift, .option, .command, .control, .function])
        guard flags.isDisjoint(with: [.command, .control, .function]), let key = event.characters else { return nil }
        if smartDelimiters, event.keyCode == 21, flags.contains(.shift) { // ANSI 4, only on dollar layouts
            let dollarKeys = ["$", "＄", "¥", "￥"]
            if flags.contains(.option) {
                return dollarKeys.contains(event.charactersIgnoringModifiers ?? "") ? "¥" : nil
            }
            guard dollarKeys.contains(key), let site = site(), site != .literal, site != .string else { return nil }
            return "$"
        }
        guard smartPunctuation, !flags.contains(.option), let ascii = Self.mathKeys[key], site() == .math else { return nil }
        return ascii
    }

    private static let mathKeys: [String: String] = {
        var keys = ["。": ".", "【": "[", "】": "]"]
        for (wide, ascii) in zip("（），．：；＝＋－＊／！？＜＞［］｛｝％＆｜＾＿", "(),.:;=+-*/!?<>[]{}%&|^_") {
            keys[String(wide)] = String(ascii)
            keys[String(ascii)] = String(ascii)
        }
        return keys
    }()
}
