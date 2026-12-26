import AppKit

@MainActor
extension WorkbenchVerification {
    static func checkEraser(_ show: SlideShow, control: PlaybackWindow, audience: NSWindow, input: SlideInputView) async throws {
        func mouse(_ target: NSView, _ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat = 0.5) throws -> NSEvent {
            let point = CGPoint(x: x * target.bounds.width, y: y * target.bounds.height)
            guard let event = NSEvent.mouseEvent(with: type, location: target.convert(point, to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: control.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { throw Failure(reason: "Cannot create eraser pointer event") }
            return event
        }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: control.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: code) else { throw Failure(reason: "Cannot create eraser key event") }
            control.sendEvent(event)
        }
        func capture(_ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["QUILLFRAME_VERIFY_SLIDES"], let root = control.contentView else { return }
            root.layoutSubtreeIfNeeded()
            let y = root.isFlipped ? root.bounds.minY : root.bounds.maxY - StudioMetrics.titlebarHeight
            let rect = CGRect(x: 0, y: y, width: 500, height: StudioMetrics.titlebarHeight)
            guard let bitmap = root.bitmapImageRepForCachingDisplay(in: rect) else { throw Failure(reason: "Missing eraser bitmap") }
            root.cacheDisplay(in: rect, to: bitmap)
            let output = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name + ".png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: output, options: .withoutOverwriting)
        }
        guard let button = view(ofType: EraserInputView.self, below: control.contentView),
              let audienceInput = view(ofType: SlideInputView.self, below: audience.contentView) else {
            throw Failure(reason: "Missing eraser or audience paper")
        }
        try require(view(ofType: EraserInputView.self, below: audience.contentView) == nil, "Only the operator gets eraser controls")
        let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        try require(control.contentView?.hitTest(center) === button, "The eraser must receive clicks")
        button.mouseDown(with: try mouse(button, .leftMouseDown, 0.5))
        button.mouseUp(with: try mouse(button, .leftMouseUp, 0.5))
        try require(show.tool == .eraser && show.strokes[1]?.count == 1 && show.clearing == nil, "Click selects eraser")
        show.tool = .pen
        try key(14, "e")
        try require(show.tool == .eraser && show.strokes[1]?.count == 1, "E selects eraser and preserves ink")
        show.setEraserRadius(1000)
        try require(show.eraserRadius == 48, "Radius upper limit")
        show.setEraserRadius(-1)
        try require(show.eraserRadius == 3, "Radius lower limit")
        show.setEraserRadius(17)
        try key(30, "]")
        let radius = show.eraserRadius
        try require(radius == 18, "Change eraser size with keyboard")
        input.mouseDown(with: try mouse(input, .leftMouseDown, 0.5, 0.55))
        input.mouseUp(with: try mouse(input, .leftMouseUp, 0.5, 0.55))
        let scale = min(input.bounds.width, input.bounds.height)
        try require(show.page == 1 && show.strokes[1]?.count == 2 && !show.isDrawing &&
                    abs((show.strokes[1]?.last?.eraseRadius ?? 0) * scale - radius) < 0.01, "Dab uses actual paper size")
        let dx = radius / input.bounds.width
        try await wait("eraser reveals paper on both screens and preserves nearby ink", in: control) {
            [input, audienceInput].allSatisfy { surface in
                hasRedInk(surface, x: 0.5 - dx * 1.3) && !hasRedInk(surface, x: 0.5) &&
                    !hasRedInk(surface, x: 0.5 + dx * 0.7) && hasRedInk(surface, x: 0.5 + dx * 1.3)
            }
        }
        try await wait("eraser cursor matches selected radius", in: control) { input.cursorRadius == radius }
        if ProcessInfo.processInfo.environment["QUILLFRAME_VERIFY_SLIDES"] != nil {
            // Let the previous tool's selection highlight finish fading before capture.
            try await Task.sleep(for: .milliseconds(160))
            try capture("Eraser")
        }
        show.tool = .pen
        show.beginStroke(at: CGPoint(x: 0.5, y: 0.55))
        show.finishStroke()
        try await wait("fresh ink over an erased patch", in: control) { input.cursorRadius == nil && hasRedInk(input, x: 0.5) }
        try key(6, "z", .command)
        try key(14, "e")
        try key(6, "z", .command)
        try require(show.strokes[1]?.count == 1, "Undo dab")
        input.mouseDown(with: try mouse(input, .leftMouseDown, 0.40, 0.55))
        input.mouseDragged(with: try mouse(input, .leftMouseDragged, 0.52, 0.55))
        input.mouseUp(with: try mouse(input, .leftMouseUp, 0.60, 0.55))
        try require(show.strokes[1]?.last?.points.count == 3, "Drag includes its release point")
        try await wait("eraser sweeps continuously between sampled points", in: control) {
            hasRedInk(input, x: 0.3) && !hasRedInk(input, x: 0.46) && !hasRedInk(input, x: 0.58) && hasRedInk(input, x: 0.7)
        }
        try key(6, "z", .command)
        try await wait("undo restores entire drag", in: control) { hasRedInk(input, x: 0.46) && hasRedInk(input, x: 0.58) }
        button.mouseDown(with: try mouse(button, .leftMouseDown, 0.5))
        try await wait("long press reveals a separate slider", in: control) {
            view(ofType: EraserInputView.self, below: control.contentView, matching: { $0.request != nil }) != nil
        }
        guard let slider = view(ofType: EraserInputView.self, below: control.contentView, matching: { $0.request != nil }),
              let token = show.clearing else { throw Failure(reason: "Missing clear slider") }
        try capture("Clear")
        func drag(from start: CGFloat, to end: CGFloat) throws {
            slider.mouseDown(with: try mouse(slider, .leftMouseDown, start))
            slider.mouseDragged(with: try mouse(slider, .leftMouseDragged, end))
            slider.mouseUp(with: try mouse(slider, .leftMouseUp, end))
        }
        try drag(from: 0.45, to: 0.99)
        try drag(from: 0.04, to: 0.8)
        try require(show.clearing == token && show.strokes[1]?.count == 1, "Off-thumb and incomplete drags keep the ink")
        try drag(from: 0.04, to: 0.98)
        try require(show.strokes[1] == nil && show.clearing == nil && show.canUndo, "Full slide clears this page and enables undo")
        try key(6, "z", .command)
        try require(show.strokes[1]?.count == 1, "Undo restores a cleared slide")
        show.requestClear()
        try key(53, "")
        try require(show.clearing == nil && show.strokes[1]?.count == 1, "Escape cancels clear")
        show.requestClear()
        guard let stale = show.clearing else { throw Failure(reason: "Missing pending clear") }
        show.go(to: 2)
        show.tool = .pen
        show.beginStroke(at: .zero)
        show.finishStroke()
        show.confirmClear(stale)
        try require(show.strokes[2]?.count == 1 && show.clearing == nil, "Slide changes invalidate a pending drag")
        show.go(to: 1)
        show.requestClear()
        if let current = show.clearing { show.confirmClear(current) }
        try require(show.strokes[2]?.count == 1, "Clearing page one preserves page two")
        print("PASS Eraser: native click/hold, radius, local cutouts on both screens, drag, slide confirmation, cancellation and undo")
    }

    private static func hasRedInk(_ input: SlideInputView, x: CGFloat) -> Bool {
        guard let root = input.window?.contentView else { return false }
        let p = input.convert(CGPoint(x: input.bounds.width * x, y: input.bounds.height * 0.55), to: root)
        let rect = CGRect(x: p.x - 1, y: p.y - 1, width: 2, height: 2)
        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: rect) else { return false }
        root.cacheDisplay(in: rect, to: bitmap)
        guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent > 0.75 && color.greenComponent < 0.5 && color.blueComponent < 0.5
    }
}
