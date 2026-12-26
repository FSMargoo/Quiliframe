import AppKit
import SwiftUI

@MainActor
extension WorkbenchVerification {
    static func checkPresentation(_ model: WorkspaceModel) async throws {
        guard model.canPresent, let snapshot = model.pdf, let show = SlideShow(pdf: snapshot.data, start: 1, preferences: model.preferences) else {
            throw Failure(reason: "Missing presentation PDF")
        }
        let local = SlideDisplay(id: 1, name: "Studio", frame: CGRect(x: 0, y: 0, width: 1100, height: 720), mirrored: false)
        let stage = SlideDisplay(id: 2, name: "Projector", frame: CGRect(x: -1280, y: 0, width: 1280, height: 720), mirrored: false)
        let mirror = SlideDisplay(id: 3, name: "Mirror", frame: local.frame, mirrored: true)
        let displays = [local, stage]
        try require(stage.presenter(in: displays, preferred: 1) == local && local.presenter(in: displays, preferred: 1) == stage,
                    "The audience can be on either screen, including negative display coordinates")
        try require(stage.presenter(in: [mirror, stage], preferred: 3) == nil && mirror.presenter(in: displays, preferred: 2) == nil
                    && local.presenter(in: [local], preferred: 1) == nil && !SlideDisplay.sameArrangement(displays, [stage])
                    && !SlideDisplay.sameArrangement(displays, [mirror, stage]) && SlideDisplay.sameArrangement(displays, [stage, local]),
                    "Reject mirroring and disconnects without treating focus changes as topology changes")

        for tool in SlideShow.Tool.allCases {
            try require(NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil) != nil,
                        "Missing slideshow icon: \(tool.symbol)")
        }
        if let display = SlideDisplay.connected.first {
            let placement = PresentationController.makeWindow(show: show, frame: display.frame) {}
            defer { placement.close() }
            try require(SlideDisplay.id(of: placement.screen) == display.id, "Identify display before revealing presenter notes")
        }
        let notes = SpeakerNotes(source: nil, defaults: nil)
        notes[1] = "Presenter only · 第一页提示"
        var ended = false
        let end = { ended = true }
        let audience = PresentationController.makeWindow(show: show, frame: stage.frame, end: end)
        let control = PresentationController.makeWindow(show: show, frame: local.frame, end: end)
        let solo = PresentationController.makeWindow(show: show, frame: stage.frame, end: end)
        let picker = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        picker.isReleasedWhenClosed = false
        let options = NSHostingView(rootView: AudiencePicker(screens: displays, preferred: local.id, selected: stage) { _ in })
        picker.contentView = options
        picker.setContentSize(options.fittingSize)
        options.layoutSubtreeIfNeeded()
        try require(options.bounds.height > 180 && options.bounds.width >= 400, "Audience chooser fits both displays")
        defer { picker.close(); for window in [audience, control, solo] { window.close() } }
        audience.contentView = NSHostingView(rootView: AudienceView(show: show))
        control.contentView = NSHostingView(rootView: PresenterConsole(show: show, notes: notes, displayName: stage.name, end: end))
        solo.contentView = NSHostingView(rootView: SoloPlaybackView(show: show, notes: notes, end: end))
        try await wait("private notes only on presenter", in: control) {
            view(ofType: NSTextView.self, below: control.contentView, matching: { $0.string == notes[1] }) != nil
        }
        try await wait("full-screen slide ready", in: audience) { view(ofType: SlidePaperView.self, below: audience.contentView)?.page != nil }
        try await wait("solo playback ready", in: solo) { view(ofType: SlideInputView.self, below: solo.contentView) != nil }
        try require(!audience.isVisible && !control.isVisible && !solo.isVisible && audience.frame == stage.frame && control.frame == local.frame,
                    "Playback windows fill the selected screen frames without ordering on screen")
        try require(view(ofType: NSTextView.self, below: audience.contentView) == nil && view(ofType: NSTextView.self, below: solo.contentView) == nil,
                    "Speaker notes must never be mounted on the audience screen or automatically appear on one screen")
        guard let input = view(ofType: SlideInputView.self, below: control.contentView),
              let paper = view(ofType: SlidePaperView.self, below: audience.contentView),
              let page = show.document.page(at: 1) else { throw Failure(reason: "Missing presentation content") }
        let expected = SlideSurface.fit(PreviewPreparation.paperSize(page), inside: stage.frame.size)
        try require(abs(paper.bounds.width - expected.width) < 1 && abs(paper.bounds.height - expected.height) < 1
                    && input.bounds.width > 100 && input.bounds.height > 100, "Slide fits black canvas at correct aspect ratio")
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            let location = input.convert(CGPoint(x: x * input.bounds.width, y: y * input.bounds.height), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                windowNumber: control.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { throw Failure(reason: "Cannot create slide pointer event") }
            return event
        }
        func key(_ code: UInt16, _ characters: String = "") throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: control.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code) else { throw Failure(reason: "Cannot create slide key event") }
            return event
        }
        control.sendEvent(try key(35, "p"))
        input.mouseDown(with: try mouse(.leftMouseDown, 0.25, 0.55))
        input.mouseDragged(with: try mouse(.leftMouseDragged, 0.75, 0.55))
        input.mouseUp(with: try mouse(.leftMouseUp, 0.75, 0.55))
        let stroke = show.strokes[1]?.first
        try require(show.page == 1 && stroke?.points.count == 2 && abs((stroke?.points.last?.x ?? 0) - 0.75) < 0.005,
                    "Presenter pen maps onto the shared paper and does not advance")
        try require(try !show.handle(key(49, " "), editing: true, end: end) && show.page == 1, "Notes keep spaces and arrows")
        if let folder = ProcessInfo.processInfo.environment["QUILLFRAME_VERIFY_SLIDES"] {
            if let root = model.window?.contentView {
                let y = root.isFlipped ? root.bounds.minY : root.bounds.maxY - StudioMetrics.titlebarHeight
                let rect = CGRect(x: root.bounds.maxX - 310, y: y, width: 310, height: StudioMetrics.titlebarHeight)
                if let bitmap = root.bitmapImageRepForCachingDisplay(in: rect) {
                    root.cacheDisplay(in: rect, to: bitmap)
                    let output = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("Toolbar.png")
                    try bitmap.representation(using: .png, properties: [:])?.write(to: output, options: .withoutOverwriting)
                }
            }
            let samples: [(NSWindow, String)] = [(control, "Presenter"), (solo, "Playback"), (audience, "Audience"), (picker, "Display")]
            for (window, name) in samples {
                guard let content = window.contentView else { throw Failure(reason: "Missing slide window content") }
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                    throw Failure(reason: "Missing offscreen slide bitmap")
                }
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let output = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name + ".png")
                try bitmap.representation(using: .png, properties: [:])?.write(to: output, options: .withoutOverwriting)
            }
        }
        control.sendEvent(try key(124))
        try await wait("audience advances from presenter keyboard", in: audience) { paper.page?.pageNumber == 2 }
        try require(show.page == 2 && show.strokes[2] == nil && notes[2].isEmpty && notes[1].contains("第一页"),
                    "Per-slide strokes and notes are independent")
        control.sendEvent(try key(121))
        try require(show.page == 2, "Page Down does not run off the end")
        control.sendEvent(try key(123))
        try require(show.page == 1 && show.strokes[1]?.count == 1, "Returning restores ink")
        show.tool = .highlighter
        show.beginStroke(at: .zero)
        show.undoStroke()
        try require(show.strokes[1]?.count == 1, "Undo removes one stroke")
        try await checkEraser(show, control: control, audience: audience, input: input)
        let settings = try JSONDecoder().decode(StudioSettings.self, from: JSONEncoder().encode(model.preferences.settings))
        let next = SlideShow(pdf: snapshot.data, start: 1, preferences: model.preferences)
        try require(settings.eraserRadius == show.eraserRadius && next?.eraserRadius == show.eraserRadius,
                    "Eraser radius persists across sessions and preference reloads")
        try require(!ended, "Canceling the clear slider must keep playback active")
        show.tool = .pointer
        show.point(at: CGPoint(x: 0.1, y: 0.5))
        show.go(to: 2)
        try require(show.pointer == nil && show.strokes[1] == nil && snapshot.data == model.pdf?.data, "Laser clears and PDF stays pristine")
        control.sendEvent(try key(53))
        try require(ended, "Escape ends the slideshow")
        print("PASS Offscreen presentation: full-frame audience, controls and notes isolation, key events, normalized pen, laser and simulated display changes")
    }
}
