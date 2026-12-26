import AppKit
import SwiftUI

/// A snapshot of the last successful compilation. The audience and presenter share
/// the page number and ink, not the PDFKit editor's scrolling, zoom or selection.
@MainActor
final class SlideShow: ObservableObject {
    enum Tool: String, CaseIterable {
        case navigate = "Navigate", pen = "Pen", highlighter = "Highlighter", pointer = "Laser pointer", eraser = "Eraser"

        var symbol: String {
            switch self {
            case .navigate: "cursorarrow"
            case .pen: "pencil.tip"
            case .highlighter: "highlighter"
            case .pointer: "laser.burst"
            case .eraser: "eraser"
            }
        }
    }

    enum Ink: String, CaseIterable {
        case coral = "Red", blue = "Blue", yellow = "Yellow", green = "Green"
        var color: Color {
            switch self {
            case .coral: StudioColor.color(0xff4448)
            case .blue: StudioColor.color(0x3481ff)
            case .yellow: StudioColor.color(0xffd331)
            case .green: StudioColor.color(0x14cb86)
            }
        }
    }

    struct Stroke {
        let ink: Ink
        let highlighted: Bool
        // Erasure is an ordered cutout in the transparent markup layer. A single
        // drag is one undo step, and subsequent ink can cross the erased area.
        let eraseRadius: CGFloat? // Fraction of the paper's shorter side.
        var points: [CGPoint] // Fractions of the paper, never the window or its black bars.
    }

    let document: CGPDFDocument
    let started = Date()
    var count: Int { document.numberOfPages }
    @Published private(set) var page: Int
    @Published var tool = Tool.navigate {
        didSet {
            if tool != oldValue { finishStroke(); pointer = nil; cancelClear() }
        }
    }
    @Published var ink = Ink.coral
    @Published private(set) var strokes: [Int: [Stroke]] = [:]
    @Published private(set) var pointer: CGPoint?
    @Published private(set) var isDrawing = false
    @Published var showsNotes = false
    @Published var showsTools = true
    private var hideTask: Task<Void, Never>?
    private var clearedPages: [Int: [[Stroke]]] = [:]
    @Published private(set) var clearing: UUID?
    @Published private(set) var eraserRadius: CGFloat
    private let preferences: StudioPreferences
    var canUndo: Bool { strokes[page]?.isEmpty == false || clearedPages[page]?.isEmpty == false }

    func setEraserRadius(_ radius: CGFloat) {
        let value = StudioSettings.clampedRadius(radius)
        guard eraserRadius != value else { return }
        eraserRadius = value
        preferences.settings.eraserRadius = value
    }

    init?(pdf: Data, start: Int, preferences: StudioPreferences) {
        guard let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
              document.numberOfPages > 0 else { return nil }
        self.document = document
        self.preferences = preferences
        eraserRadius = preferences.settings.eraserRadius
        page = min(max(1, start), document.numberOfPages)
    }

    func go(to number: Int) {
        guard (1...count).contains(number), page != number else { return }
        finishStroke()
        cancelClear()
        pointer = nil
        page = number
    }

    func showToolsBriefly() {
        if !showsTools { showsTools = true }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.showsTools = false
        }
    }

    func beginStroke(at point: CGPoint, paperSize: CGSize = .zero) {
        cancelClear()
        var radius: CGFloat?
        if tool == .eraser {
            let scale = min(paperSize.width, paperSize.height)
            guard scale > 0, strokes[page]?.isEmpty == false else { return }
            radius = eraserRadius / scale
        } else if tool != .pen && tool != .highlighter { return }
        strokes[page, default: []].append(Stroke(ink: ink, highlighted: tool == .highlighter, eraseRadius: radius, points: [point]))
        isDrawing = true
    }

    func continueStroke(at point: CGPoint) {
        guard isDrawing, let last = strokes[page]?.indices.last, strokes[page]?[last].points.last != point else { return }
        strokes[page]?[last].points.append(point)
    }

    func finishStroke() { if isDrawing { isDrawing = false } }

    func point(at position: CGPoint?) {
        if tool == .pointer, position != pointer { pointer = position }
    }

    func undoStroke() {
        cancelClear()
        finishStroke()
        if strokes[page]?.isEmpty == false {
            strokes[page]?.removeLast()
        } else if let previous = clearedPages[page]?.popLast() {
            strokes[page] = previous
        }
    }

    func requestClear() {
        guard strokes[page]?.isEmpty == false else { return }
        finishStroke()
        clearing = UUID()
    }

    func cancelClear() {
        if clearing != nil { clearing = nil; showToolsBriefly() }
    }

    func confirmClear(_ request: UUID) {
        guard clearing == request, let marks = strokes[page], !marks.isEmpty else { return }
        clearedPages[page, default: []].append(marks)
        strokes[page] = nil
        cancelClear()
    }

    /// Do not reinterpret an IME composition, an arrow or a space in a notes editor.
    func handle(_ event: NSEvent, editing: Bool, end: () -> Void) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .command && event.charactersIgnoringModifiers == "w" { end(); return true }
        if event.keyCode == 53 {
            if clearing != nil { cancelClear() } else { end() }
            return true
        }
        guard !editing else { return false }
        if flags == .command, event.charactersIgnoringModifiers == "z" { undoStroke(); return true }
        guard flags.isEmpty || flags == .shift else { return false }
        switch event.keyCode {
        case 123, 126, 116, 51: go(to: page - 1) // Left, Up, Page Up, Delete
        case 124, 125, 121, 36, 76: go(to: page + 1)
        case 49: go(to: page + (flags == .shift ? -1 : 1))
        case 115: go(to: 1)
        case 119: go(to: count)
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "p": tool = tool == .pen ? .navigate : .pen
            case "h": tool = tool == .highlighter ? .navigate : .highlighter
            case "l": tool = tool == .pointer ? .navigate : .pointer
            case "v": tool = .navigate
            case "e": cancelClear(); tool = .eraser
            case "[" where tool == .eraser: setEraserRadius(eraserRadius - 1)
            case "]" where tool == .eraser: setEraserRadius(eraserRadius + 1)
            default: return false
            }
            showToolsBriefly()
        }
        return true
    }
}

/// Kept out of SlideShow and the project tree: no notes are embedded in the
/// projected page, exported PDF, source, or a project archive. Page numbers are 1-based.
@MainActor
final class SpeakerNotes: ObservableObject {
    private let defaults: UserDefaults?
    private let key: String?
    @Published private var notes: [String: String]
    var isPersistent: Bool { defaults != nil && key != nil }

    init(source: URL?, defaults: UserDefaults?) {
        self.defaults = defaults
        key = source.map { "speakerNotes.v1." + $0.standardizedFileURL.path }
        notes = key.flatMap { defaults?.dictionary(forKey: $0) as? [String: String] } ?? [:]
    }

    subscript(page: Int) -> String {
        get { notes[String(page), default: ""] }
        set {
            notes[String(page)] = newValue.isEmpty ? nil : newValue
            if let key { defaults?.set(notes, forKey: key) }
        }
    }
}
