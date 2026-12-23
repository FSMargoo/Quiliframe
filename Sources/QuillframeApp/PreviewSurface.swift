import AppKit
import PDFKit
import QuartzCore
import QuillframeCore

/// The displayed PDFView is never reloaded. A replacement gets its document,
/// viewport, and initial pixels before it takes over the same rectangle.
@MainActor
final class PreviewSurface: NSView {
    private(set) var front: PreviewPDFView?
    private(set) var displayedTicket: UUID?
    private var displayedData: Data?
    private weak var commands: PreviewCommands?
    private var onSourceClick: ((PreviewLocation, UUID) -> Void)?
    private var desired: PDFSnapshot?
    private var invalidTicket: UUID?
    private var preparation: Task<Void, Never>?
    private var epoch = UUID()
    private var active = false

    /// In-memory evidence for the offscreen performance regression. Measured
    /// main-thread work excludes the worker's parse/raster and compile time.
    private(set) var lastInstallTime: Duration = .zero
    private(set) var lastLayoutTime: Duration = .zero

    typealias Painter = (PreviewPreparation.Layout, Data) async -> CGImage?
    private let paint: Painter

    override convenience init(frame: NSRect) {
        self.init(frame: frame, paint: { await PreviewPreparation.paint($0, from: $1) })
    }

    init(frame: NSRect, paint: @escaping Painter) {
        self.paint = paint
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = PreviewPDFView.matte.cgColor
    }
    required init?(coder: NSCoder) { nil }

    func update(_ snapshot: PDFSnapshot?, active: Bool, commands: PreviewCommands,
                onSourceClick: @escaping (PreviewLocation, UUID) -> Void) {
        if self.commands !== commands {
            disconnect()
            self.commands = commands
            commands.attach(self)
        }
        self.onSourceClick = onSourceClick
        let activating = active && !self.active
        if !active && self.active { epoch = UUID() }
        self.active = active
        desired = snapshot
        if activating { needsLayout = true }
        if activating && displayedTicket == snapshot?.id {
            DispatchQueue.main.async { [weak self] in self?.applyReveal() }
        }
        prepareNext()
    }

    override func layout() {
        super.layout()
        guard active else { return }
        if let front, front.frame != bounds { front.frame = bounds }
        prepareNext()
    }

    func reset() {
        epoch = UUID()
        desired = nil
        invalidTicket = nil
        displayedData = nil
        displayedTicket = nil
        front?.removeFromSuperview()
        front = nil
    }

    func disconnect() {
        commands?.detach(self)
        commands = nil
        onSourceClick = nil
        active = false
        reset()
    }

    func applyReveal() {
        guard active, let commands, let front, let ticket = displayedTicket,
              let whereTo = commands.takeReveal(for: ticket) else { return }
        front.reveal(whereTo)
    }

    private func isWanted(_ ticket: UUID, in epoch: UUID) -> Bool {
        active && !bounds.isEmpty && epoch == self.epoch && desired?.id == ticket
    }

    private func prepareNext() {
        guard active, !bounds.isEmpty, preparation == nil, let desired,
              desired.id != displayedTicket, desired.id != invalidTicket else { return }
        let epoch = self.epoch
        let previous = displayedData
        preparation = Task { [weak self] in
            let prepared = await PreviewPreparation.document(from: desired.data, replacing: previous)
            guard let self else { return }
            if isWanted(desired.id, in: epoch) {
                switch prepared {
                case .unchanged:
                    // Same paper, new source map. Don't reset native selection or scroll.
                    displayedTicket = desired.id
                    front?.clearMarker()
                    applyReveal()
                case .invalid:
                    invalidTicket = desired.id
                case .parsed(let document):
                    await stage(document, for: desired, in: epoch)
                }
            }
            preparation = nil
            prepareNext()
        }
    }

    private func stage(_ document: PDFDocument, for snapshot: PDFSnapshot, in epoch: UUID) async {
        let replacement = PreviewPDFView(frame: bounds)
        replacement.alphaValue = 0
        addSubview(replacement, positioned: .below, relativeTo: front)
        defer {
            if front !== replacement { replacement.removeFromSuperview() }
        }
        var documentInstalled = false
        while isWanted(snapshot.id, in: epoch) {
            let viewport = front?.viewport ?? commands?.savedViewport ?? PreviewViewport()
            let frame = bounds
            let backingScale = window?.backingScaleFactor ?? 2
            let layoutStarted = ContinuousClock.now
            replacement.frame = frame
            if !documentInstalled {
                replacement.install(document, at: viewport)
                documentInstalled = true
            } else {
                replacement.restore(viewport)
            }
            let layout = replacement.paperLayout(backingScale: backingScale)
            lastLayoutTime = ContinuousClock.now - layoutStarted
            let image = await paint(layout, snapshot.data)
            guard isWanted(snapshot.id, in: epoch) else { return }
            // Scrolling or resizing while the worker painted invalidates only the
            // paper it painted, never the currently displayed view.
            guard bounds == frame, window?.backingScaleFactor ?? 2 == backingScale,
                  viewport == (front?.viewport ?? commands?.savedViewport ?? PreviewViewport()) else { continue }
            guard let image else { invalidTicket = snapshot.id; return }
            commit(replacement, image: image, snapshot: snapshot)
            return
        }
    }

    private func commit(_ replacement: PreviewPDFView, image: CGImage, snapshot: PDFSnapshot) {
        let started = ContinuousClock.now
        let old = front
        let firstResponder = window?.firstResponder as? NSView
        let transferFocus = old.map { previous in
            firstResponder === previous || firstResponder?.isDescendant(of: previous) == true
        } ?? false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        replacement.bridgePaper(with: image)
        front = replacement
        displayedTicket = snapshot.id
        displayedData = snapshot.data
        replacement.alphaValue = 1
        old?.removeFromSuperview()
        if transferFocus { window?.makeFirstResponder(replacement) }
        CATransaction.commit()
        lastInstallTime = ContinuousClock.now - started

        replacement.onViewportChange = { [weak self, weak replacement] in
            guard let self, self.front === replacement else { return }
            self.commands?.report(from: self)
        }
        replacement.onSourceClick = { [weak self, weak replacement] location in
            guard let self, self.front === replacement, let ticket = self.displayedTicket else { return }
            self.onSourceClick?(location, ticket)
        }
        commands?.report(from: self)
        applyReveal()
    }
}
