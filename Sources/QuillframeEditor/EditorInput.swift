import AppKit

@MainActor
final class EditorInput: NSObject {
    private weak var surface: EditorSurface?
    private let session: InputSourceSession
    let indicator = InputIndicator(frame: .zero)
    var settings = EditorInputSettings() {
        didSet {
            guard oldValue != settings else { return }
            if settings.indicator == .off { indicator.hide() }
            refresh(announce: true)
        }
    }
    var enabled = true {
        willSet { if enabled && !newValue { endSession() } }
        didSet { if enabled && !oldValue { refresh(announce: true) } }
    }
    private var focused = false
    private var inMath = false
    private var pending = false
    private var announce = false
    private var lastKey: ContinuousClock.Instant?

    init(surface: EditorSurface, keyboard: KeyboardSources) {
        self.surface = surface
        session = InputSourceSession(keyboard: keyboard)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(sourceChanged),
                                               name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
    }

    private var hasFocus: Bool {
        guard enabled, let text = surface?.textView, let window = text.window else { return false }
        return window.isKeyWindow && window.firstResponder === text && !window.isMiniaturized &&
            !text.isHiddenOrHasHiddenAncestor && text.isEditable
    }

    @objc private func sourceChanged() {
        guard hasFocus, settings.indicator != .off || settings.switchSources else { return }
        let previous = session.source
        session.observe()
        if previous != session.source { refresh(announce: true) }
    }

    func beganTyping() {
        let now = ContinuousClock.now
        if let lastKey, now - lastKey > .seconds(2) { refresh(announce: true) }
        lastKey = now
    }

    func endSession(restore: Bool = true) {
        indicator.hide()
        session.end(restore: restore && hasFocus && surface?.textView.hasMarkedText() == false)
        focused = false
        inMath = false
        lastKey = nil
        announce = false
    }

    /// Key interpretation, storage editing, and adjustment of a paired selection can all
    /// send separate notifications. Only the final, stable insertion point counts.
    func refresh(announce: Bool = false) {
        self.announce = self.announce || announce
        guard !pending, enabled else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.update()
        }
    }

    private func update() {
        guard let surface, hasFocus else { endSession(restore: false); return }
        let text = surface.textView
        guard !text.hasMarkedText() else { indicator.hide(); return }
        if settings.indicator == .off && !settings.switchSources { endSession(); return }
        let selection = text.selectedRange()
        guard text.selectedRanges.count == 1, selection.length == 0,
              let site = surface.inputSite(at: selection.location) else {
            indicator.hide()
            if !settings.switchSources { session.update(wantsEnglish: false) }
            return
        }
        if !focused { session.observe() }
        session.update(wantsEnglish: settings.switchSources && site.scope != .prose)
        let math = site.scope == .math
        let show = announce || !focused || math != inMath || settings.indicator == .always && indicator.isHidden
        focused = true
        inMath = math
        announce = false
        guard settings.indicator != .off else { return }
        if show {
            indicator.show(source: session.source?.label, math: math, briefly: settings.indicator == .automatic)
        }
        if !indicator.title.isEmpty { indicator.place(in: surface, at: selection.location) }
    }

    func reposition() {
        if !indicator.title.isEmpty { refresh() }
    }
}
