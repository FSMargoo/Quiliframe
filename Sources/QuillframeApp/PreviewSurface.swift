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
        front?.retire()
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
        guard active, let commands, let front, let ticket = displayedTicket, desired?.id == ticket,
              let reveal = commands.reveal(for: ticket) else { return }
        commands.consume(reveal)
        if reveal.followsEditor {
            if !front.isUserNavigating { front.follow(reveal.location) }
        } else {
            front.reveal(reveal.location)
        }
    }

    private func stagedFollow(for ticket: UUID) -> PreviewCommands.Reveal? {
        guard let reveal = commands?.reveal(for: ticket), reveal.followsEditor else { return nil }
        return reveal
    }

    private func isWanted(_ ticket: UUID, in epoch: UUID) -> Bool {
        active && !bounds.isEmpty && epoch == self.epoch && desired?.id == ticket
    }

    private func prepareNext() {
        guard active, !bounds.isEmpty, preparation == nil, front?.isUserNavigating != true, let desired,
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
                    commands?.report(from: self)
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
            if front !== replacement { replacement.retire() }
        }
        var documentInstalled = false
        while isWanted(snapshot.id, in: epoch), front?.isUserNavigating != true {
            let viewport = front?.viewport ?? commands?.savedViewport ?? PreviewViewport()
            let follow = stagedFollow(for: snapshot.id)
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
            if let follow { replacement.follow(follow.location) }
            let layout = replacement.paperLayout(backingScale: backingScale)
            lastLayoutTime = ContinuousClock.now - layoutStarted
            let image = await paint(layout, snapshot.data)
            guard isWanted(snapshot.id, in: epoch), front?.isUserNavigating != true else { return }
            // Capture the newest pan and zoom, and drop stale caret positions.
            // PDFKit can also settle its own clip geometry while we waited.
            guard bounds == frame, window?.backingScaleFactor ?? 2 == backingScale,
                  viewport == (front?.viewport ?? commands?.savedViewport ?? PreviewViewport()),
                  follow?.id == stagedFollow(for: snapshot.id)?.id,
                  layout.matches(replacement.paperLayout(backingScale: backingScale)) else { continue }
            guard let image else { invalidTicket = snapshot.id; return }
            if let follow { commands?.consume(follow) }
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
        old?.retire()
        if transferFocus { window?.makeFirstResponder(replacement) }
        CATransaction.commit()
        lastInstallTime = ContinuousClock.now - started

        replacement.onViewportChange = { [weak self, weak replacement] in
            guard let self, self.front === replacement else { return }
            self.commands?.report(from: self)
            self.prepareNext()
        }
        replacement.onUserNavigation = { [weak self, weak replacement] in
            guard let self, self.front === replacement else { return }
            self.commands?.userNavigated()
        }
        replacement.sourceClickState = { [weak self, weak replacement] in
            guard let self, let replacement, self.active, self.front === replacement,
                  let ticket = self.displayedTicket else { return nil }
            return (ticket, self.desired?.id == ticket && self.commands?.isPickingSource == true)
        }
        replacement.onSourceClick = { [weak self, weak replacement] location, ticket in
            guard let self, let replacement, self.active, self.front === replacement, self.displayedTicket == ticket else { return }
            self.onSourceClick?(location, ticket)
        }
        commands?.report(from: self)
        applyReveal()
    }
}
