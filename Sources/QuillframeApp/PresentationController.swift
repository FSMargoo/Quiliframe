import AppKit
import SwiftUI

extension WorkspaceModel {
    var canPresent: Bool {
        !presentsWelcome && !presentsSettings && !loadingProject && isPreviewCurrent && (pdf?.pageCount ?? 0) > 0
    }

    func playSlides(fromCurrentPage: Bool = false) {
        guard canPresent, let pdf, let window, window.attachedSheet == nil else { return }
        let start = fromCurrentPage && preview.displayedTicket == pdf.id ? preview.currentPage : 1
        presentation.request(from: self, snapshot: pdf, start: max(1, start), editor: window)
    }
}

/// Identities survive focus and screen order changes; mirrored outputs cannot
/// safely host a presenter console. The editor's display is preferred for notes.
struct SlideDisplay: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let frame: CGRect
    let mirrored: Bool

    @MainActor static func id(of screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    @MainActor static var connected: [Self] {
        NSScreen.screens.compactMap { screen in
            guard let id = id(of: screen) else { return nil }
            return Self(id: id, name: screen.localizedName, frame: screen.frame, mirrored: CGDisplayIsInMirrorSet(id) != 0)
        }
    }

    func presenter(in screens: [Self], preferred: CGDirectDisplayID?) -> Self? {
        guard !mirrored else { return nil }
        let privateScreens = screens.filter { $0.id != id && !$0.mirrored && !$0.frame.intersects(frame) }
        return privateScreens.first { $0.id == preferred } ?? privateScreens.first
    }

    static func sameArrangement(_ before: [Self], _ after: [Self]) -> Bool {
        before.count == after.count && before.allSatisfy(after.contains)
    }
}

/// Scope key routing to the two slideshow windows. A text view with an active
/// input method must get Escape first to cancel its pending composition.
final class PlaybackWindow: NSWindow {
    var show: SlideShow?
    var onEnd: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func performClose(_ sender: Any?) { onEnd?() }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let show, let onEnd {
            let editor = firstResponder as? NSTextView
            if editor?.hasMarkedText() != true,
               show.handle(event, editing: editor?.isEditable == true, end: onEnd) { return }
        }
        super.sendEvent(event)
    }
}

@MainActor
final class PresentationController: NSObject, NSWindowDelegate {
    private weak var editor: NSWindow?
    private var audience: PlaybackWindow?
    private var console: PlaybackWindow?
    private var previousOptions: NSApplication.PresentationOptions?
    private var topology: [SlideDisplay] = []
    private var projected: SlideDisplay?
    private var privateScreen: SlideDisplay?
    private var picker: NSWindow?
    private var draftNotes: (session: UUID, notes: SpeakerNotes)?
    private var onDisplayChange: (() -> Void)?
    var isPlaying: Bool { audience != nil }

    func request(from model: WorkspaceModel, snapshot: PDFSnapshot, start: Int, editor: NSWindow) {
        guard !isPlaying, picker == nil else { return }
        let screens = SlideDisplay.connected
        guard let primary = screens.first else {
            model.announce("No display available", icon: "display.trianglebadge.exclamationmark")
            return
        }
        let preferred = SlideDisplay.id(of: editor.screen)
        let startOn: (SlideDisplay) -> Void = { [weak self, weak model, weak editor] screen in
            guard let self, let model, let editor, model.canPresent, model.pdf?.id == snapshot.id else { return }
            guard SlideDisplay.sameArrangement(screens, SlideDisplay.connected) else {
                model.announce("Displays changed. Choose a screen again.", icon: "display")
                return
            }
            guard let show = SlideShow(pdf: snapshot.data, start: start, preferences: model.preferences) else {
                model.announce("Couldn’t read the typeset slides", icon: "exclamationmark.triangle")
                return
            }
            let notes = self.notes(for: model)
            model.preview.cancelSourcePicking()
            self.onDisplayChange = { [weak model] in
                model?.announce("Displays changed. Slideshow ended.", icon: "display")
            }
            self.begin(show: show, notes: notes, editor: editor, audience: screen,
                       presenter: screen.presenter(in: screens, preferred: preferred), screens: screens)
        }
        guard screens.count > 1 else { startOn(primary); return }

        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true
        sheet.isReleasedWhenClosed = false
        sheet.appearance = NSAppearance(named: .darkAqua)
        let initial = screens.first { $0.id != preferred && !$0.mirrored } ?? primary
        var selection = initial
        let content = NSHostingView(rootView: AudiencePicker(screens: screens, preferred: preferred, selected: initial) {
            [weak editor, weak sheet] choice in
            guard let editor, let sheet else { return }
            if let choice { selection = choice }
            editor.endSheet(sheet, returnCode: choice == nil ? .cancel : .OK)
        })
        sheet.contentView = content
        sheet.setContentSize(content.fittingSize)
        picker = sheet
        editor.beginSheet(sheet) { [weak self, weak sheet] response in
            guard let self, let sheet, self.picker === sheet else { return }
            self.picker = nil
            if response == .OK { startOn(selection) }
        }
    }

    private func notes(for model: WorkspaceModel) -> SpeakerNotes {
        if let root = model.root, let entry = model.entry {
            return SpeakerNotes(source: entry.url(in: root), defaults: model.preferences.remembersSystemRecents ? .standard : nil)
        }
        if let draftNotes, draftNotes.session == model.sessionID { return draftNotes.notes }
        let notes = SpeakerNotes(source: nil, defaults: nil)
        draftNotes = (model.sessionID, notes)
        return notes
    }

    private func begin(show: SlideShow, notes: SpeakerNotes, editor: NSWindow, audience screen: SlideDisplay,
                       presenter: SlideDisplay?, screens: [SlideDisplay]) {
        self.editor = editor
        topology = screens
        projected = screen
        privateScreen = presenter
        let end: () -> Void = { [weak self] in self?.end() }
        let stage = Self.makeWindow(show: show, frame: screen.frame, end: end)
        stage.title = "Quillframe — Slideshow"
        if let presenter {
            stage.contentView = NSHostingView(rootView: AudienceView(show: show))
            let controls = Self.makeWindow(show: show, frame: presenter.frame, end: end)
            controls.title = "Quillframe — Presenter"
            controls.contentView = NSHostingView(rootView: PresenterConsole(show: show, notes: notes, displayName: screen.name, end: end))
            console = controls
        } else {
            stage.contentView = NSHostingView(rootView: SoloPlaybackView(show: show, notes: notes, end: end))
        }
        audience = stage
        previousOptions = NSApp.presentationOptions
        NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        stage.delegate = self
        console?.delegate = self
        stage.makeKeyAndOrderFront(nil)
        guard isPlaying else { return }
        // Check actual AppKit placement before ever ordering a private window.
        guard validPlacement else { stopForDisplayChange(); return }
        console?.makeKeyAndOrderFront(nil)
        // A notes editor should receive typing only after an explicit click.
        console?.makeFirstResponder(nil)
        if isPlaying && !validPlacement { stopForDisplayChange() }
    }

    static func makeWindow(show: SlideShow, frame: CGRect, end: @escaping () -> Void) -> PlaybackWindow {
        let window = PlaybackWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.show = show
        window.onEnd = end
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.isMovable = false
        window.level = .floating
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace, .ignoresCycle]
        window.animationBehavior = .none
        window.tabbingMode = .disallowed
        window.acceptsMouseMovedEvents = true
        window.setFrame(frame, display: false)
        return window
    }

    private var validPlacement: Bool {
        guard SlideDisplay.sameArrangement(topology, SlideDisplay.connected), let audience, let projected,
              SlideDisplay.id(of: audience.screen) == projected.id else { return false }
        if let console, let privateScreen {
            return SlideDisplay.id(of: console.screen) == privateScreen.id && !console.frame.intersects(audience.frame)
        }
        return console == nil && privateScreen == nil
    }

    @objc private func screensChanged() {
        if isPlaying && !validPlacement { stopForDisplayChange() }
    }

    func windowDidChangeScreen(_ notification: Notification) { screensChanged() }
    func windowWillClose(_ notification: Notification) { end() }

    private func stopForDisplayChange() {
        let notify = onDisplayChange
        end()
        notify?()
    }

    func end() {
        if let dialog = picker {
            picker = nil
            dialog.sheetParent?.endSheet(dialog, returnCode: .cancel)
        }
        guard let audience else { return }
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        self.audience = nil
        // Remove the private view first, also on unplug / mirroring or app quit.
        for window in [console, audience].compactMap({ $0 }) {
            window.delegate = nil
            window.orderOut(nil)
            window.contentView = nil
            window.show = nil
            window.onEnd = nil
            window.close()
        }
        console = nil
        projected = nil
        privateScreen = nil
        topology = []
        onDisplayChange = nil
        if let previousOptions { NSApp.presentationOptions = previousOptions }
        previousOptions = nil
        editor?.makeKeyAndOrderFront(nil)
        editor = nil
    }
}
