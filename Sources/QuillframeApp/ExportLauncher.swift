import AppKit
import SwiftUI

@MainActor
struct ExportLauncher: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var presentation = ExportPresentation()

    var body: some View {
        StudioIconButton(symbol: "square.and.arrow.up", title: "Export files",
                         selected: presentation.isShown, size: 31, glyphSize: 17) {
            presentation.toggle(model: model, reduceMotion: reduceMotion)
        }
        .background(ExportAnchor(presentation: presentation))
        .accessibilityAddTraits(presentation.isShown ? .isSelected : [])
        .disabled(!model.hasDocuments || model.isExporting)
        .onChange(of: model.sessionID) { _, _ in presentation.close() }
        .onChange(of: model.presentsWelcome) { _, welcome in if welcome { presentation.close() } }
    }
}

@MainActor
private final class ExportPresentation: NSObject, ObservableObject, NSPopoverDelegate {
    @Published private(set) var isShown = false
    weak var anchor: NSView?
    private var panel: NSPopover?

    func toggle(model: WorkspaceModel, reduceMotion: Bool) {
        if panel?.isShown == true { close(); return }
        guard let anchor, anchor.window?.isVisible == true else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        // Keep the native material, arrow, focus and dismissal. Replace the
        // panel's long zoom with a brief fade of its contents only.
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.delegate = self
        let reduced = reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView: ExportMenu(model: model, reduceMotion: reduced) { [weak self] command in
            self?.close()
            // Let AppKit remove the transient window before presenting any save sheet.
            DispatchQueue.main.async { model.performExport(command) }
        })
        popover.contentSize = NSSize(width: 298, height: 188)
        panel = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        isShown = popover.isShown
    }

    func close() {
        panel?.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === panel else { return }
        panel = nil
        isShown = false
    }
}

@MainActor
private struct ExportAnchor: NSViewRepresentable {
    let presentation: ExportPresentation

    func makeNSView(context: Context) -> NSView {
        let anchor = Anchor()
        anchor.setAccessibilityElement(false)
        presentation.anchor = anchor
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) { presentation.anchor = view }

    private final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct ExportMenu: View {
    @ObservedObject var model: WorkspaceModel
    let reduceMotion: Bool
    let select: (ExportCommand) -> Void
    @StudioState private var appeared = false

    var body: some View {
        VStack(spacing: 0) {
            Text("Export files")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity).frame(height: 32)
                .accessibilityAddTraits(.isHeader)
            StudioDivider().padding(.horizontal, 7)
            VStack(spacing: 0) {
                ForEach(ExportCommand.allCases) { command in
                    Button { select(command) } label: {
                        Text(command.rawValue)
                            .font(.system(size: 12.5))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9).frame(height: 24)
                    }
                    .buttonStyle(StudioButtonStyle())
                    .disabled(command.requiresPDF && !model.canExport)
                }
            }
            .padding(.horizontal, 5).padding(.top, 4).padding(.bottom, 7)
        }
        .foregroundStyle(.primary)
        .frame(width: 298)
        .opacity(reduceMotion || appeared ? 1 : 0.8)
        .onAppear { appeared = true }
        .animation(StudioMotion.selection(reduced: reduceMotion), value: appeared)
    }
}
