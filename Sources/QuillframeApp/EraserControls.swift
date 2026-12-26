import AppKit
import SwiftUI

struct EraserRadius: View {
    @ObservedObject var show: SlideShow

    var body: some View {
        HStack(spacing: 5) {
            Text("Radius").foregroundStyle(StudioColor.secondary)
            Slider(value: Binding(get: { show.eraserRadius }, set: show.setEraserRadius), in: StudioSettings.eraserRange)
                .controlSize(.small).tint(StudioColor.accent)
                .accessibilityLabel("Eraser radius").accessibilityValue("\(Int(show.eraserRadius)) points")
            Text("\(Int(show.eraserRadius)) pt").monospacedDigit().frame(width: 31, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 3).help("Eraser radius ([ / ])")
    }
}

struct EraserButton: View {
    @ObservedObject var show: SlideShow
    @StudioState private var hovered = false
    @StudioState private var pressed = false

    var body: some View {
        let selected = show.tool == .eraser
        Image(systemName: SlideShow.Tool.eraser.symbol)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(selected ? .white : StudioColor.secondary)
            .frame(width: 29, height: 29)
            .background(selected ? StudioColor.accent : hovered ? StudioColor.hover : .clear,
                        in: RoundedRectangle(cornerRadius: StudioMetrics.buttonRadius))
            .overlay { EraserInput(show: show, request: nil) { pressed = $0 > 0 } }
            .opacity(pressed ? 0.65 : 1)
            .onHover { hovered = $0 }
            .help("Eraser (E) · Hold to clear this slide")
            .accessibilityElement(children: .ignore).accessibilityLabel("Eraser")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { show.tool = .eraser }
            .accessibilityAction(named: "Show clear slider") { show.requestClear() }
    }
}

struct ClearSlideSlider: View {
    @ObservedObject var show: SlideShow
    let request: UUID
    @StudioState private var progress: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { track in
            let travel = track.size.width - track.size.height
            let offset = travel * progress
            ZStack(alignment: .leading) {
                Capsule().fill(StudioColor.red.opacity(0.10))
                Capsule().fill(StudioColor.red.opacity(0.25)).frame(width: offset + track.size.height)
                Text("Slide to clear page \(show.page)")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(StudioColor.text)
                    .frame(maxWidth: .infinity).opacity(max(0, 1 - progress * 3))
                Circle().fill(StudioColor.red)
                    .overlay {
                        Image(systemName: progress == 1 ? "checkmark" : "chevron.right")
                            .font(.system(size: 12, weight: .bold)).foregroundStyle(StudioColor.top)
                    }
                    .frame(width: track.size.height).offset(x: offset)
            }
            .overlay { EraserInput(show: show, request: request) { value in
                withAnimation(value == 0 && !reduceMotion ? .easeOut(duration: 0.13) : nil) { progress = value }
            } }
        }
        .frame(width: 305, height: 27)
        .accessibilityElement(children: .ignore).accessibilityLabel("Clear annotations on page \(show.page)")
        .accessibilityValue("\(Int(progress * 100)) percent")
        .accessibilityHint("Increase to 100 percent, then activate to confirm.")
        .accessibilityAdjustableAction { direction in
            progress = min(1, max(0, progress + (direction == .increment ? 0.25 : -0.25)))
        }
        .accessibilityAction { if progress == 1 { show.confirmClear(request) } }
        StudioIconButton(symbol: "xmark", title: "Cancel (Esc)", size: 29, glyphSize: 12) { show.cancelClear() }
    }
}

private struct EraserInput: NSViewRepresentable {
    let show: SlideShow
    let request: UUID?
    let update: (CGFloat) -> Void

    func makeNSView(context: Context) -> EraserInputView { EraserInputView() }
    func updateNSView(_ view: EraserInputView, context: Context) {
        view.show = show
        view.request = request
        view.update = update
    }
}

/// Keep mouse capture on the original control: releasing a hold cannot also
/// operate the newly revealed slider. A fresh drag must start on its left thumb.
final class EraserInputView: NSView {
    weak var show: SlideShow?
    var request: UUID?
    var update: ((CGFloat) -> Void)?
    private var hold: Task<Void, Never>?
    private var origin: CGPoint?
    private var dragged = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let show, request == show.clearing else { return }
        window?.makeFirstResponder(nil)
        let start = convert(event.locationInWindow, from: nil)
        guard request == nil || start.x <= bounds.height else { return }
        origin = start
        dragged = false
        guard request == nil else { return }
        update?(1)
        let page = show.page
        hold = Task { [weak self, weak show] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.window != nil, let show, show.page == page,
                  show.strokes[page]?.isEmpty == false else { return }
            self.resetPress()
            show.requestClear()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin else { return }
        let point = convert(event.locationInWindow, from: nil)
        if request == nil {
            if !bounds.contains(point) || hypot(point.x - origin.x, point.y - origin.y) > 8 { resetPress() }
        } else {
            dragged = true
            update?(progress(at: point, from: origin))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let origin, let show else { return }
        defer { resetPress() }
        let point = convert(event.locationInWindow, from: nil)
        if let request {
            if dragged && progress(at: point, from: origin) == 1 { show.confirmClear(request) }
        } else if bounds.contains(point), show.clearing == nil {
            show.tool = .eraser
            show.showToolsBriefly()
        }
    }

    private func progress(at point: CGPoint, from start: CGPoint) -> CGFloat {
        guard abs(point.y - bounds.midY) <= bounds.height else { return 0 }
        return min(1, max(0, (point.x - start.x) / max(1, bounds.width - bounds.height)))
    }

    private func resetPress() {
        hold?.cancel()
        hold = nil
        origin = nil
        update?(0)
    }
}
