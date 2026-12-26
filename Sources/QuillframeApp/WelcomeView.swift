import AppKit
import Foundation
import SwiftUI

struct WelcomeView: View {
    let model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences
    @ObservedObject var catalog: TemplateCatalog
    @Environment(\.displayScale) private var displayScale
    @StudioState private var templateID = DocumentTemplate.defaultForNewDocument.id
    @StudioState private var filter = ""
    @StudioState private var modificationDates: [URL: Date] = [:]
    @FocusState private var filterFocused: Bool
    @StudioState private var dismissingDraft: DraftRecoveryRecord?

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"

    var body: some View {
        GeometryReader { geometry in
            let split = (geometry.size.width * 380 / 780 * displayScale).rounded() / displayScale
            HStack(spacing: 0) {
                documentsPane
                    .frame(width: split)
                    .frame(maxHeight: .infinity, alignment: .top)
                hairline(vertical: true)
                recentPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(WelcomeColor.text)
        .task { await catalog.loadIfNeeded() }
        .task(id: preferences.recent) {
            await loadModificationDates(for: preferences.recent.map(\.url))
        }
    }

    private var selectedTemplate: DocumentTemplate {
        catalog.templates.first { $0.id == templateID } ?? .defaultForNewDocument
    }

    private var templateTools: some View {
        HStack(spacing: 11) {
            if case let .failed(message) = catalog.status {
                Button {
                    Task { await catalog.loadIfNeeded() }
                } label: {
                    Label("Retry Loading Templates", systemImage: "exclamationmark.circle")
                }
                .help(message)
                .accessibilityHint(message)
            } else {
                Button {
                    model.importTemplate { templateID = $0.uuidString }
                } label: {
                    Label("Add Template…", systemImage: "plus")
                }
                .help("Keep a personal copy of a self-contained Typst (.typ) file.")
                .disabled(!catalog.canManage)
                if let id = UUID(uuidString: selectedTemplate.id) {
                    Button {
                        model.removeTemplate(id, name: selectedTemplate.name) {
                            if templateID == id.uuidString { templateID = DocumentTemplate.defaultForNewDocument.id }
                        }
                    } label: {
                        Label("Remove…", systemImage: "trash")
                    }
                    .help("Remove the selected personal template.")
                    .disabled(!catalog.canManage)
                }
                if catalog.status == .busy {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading personal templates")
                }
            }
        }
        .buttonStyle(.link)
        .font(.system(size: 11))
        .frame(height: 20, alignment: .leading)
        .padding(.leading, 3)
    }

    @ViewBuilder private var createFromTemplate: some View {
        let template = selectedTemplate
        switch template.content {
        case .text:
            documentAction("Create from Template", subtitle: template.detail) { model.openTemplate(template) }
        case .cucSlides:
            if model.downloadingTemplateProject {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("Downloading CUC Slides from GitHub…").font(.system(size: 11))
                }
                .frame(height: 36)
            } else {
                documentAction("Download & Create Project…", subtitle: "Requires internet; opens a new local folder.") {
                    model.openTemplate(template)
                }
            }
        }
    }

    private var documentsPane: some View {
        VStack(spacing: 0) {
            WelcomeEmblem()
                .frame(width: 150, height: 150)
                .padding(.top, 15)
                .padding(.bottom, 9)

            Text("Quillframe macOS v\(Self.version)")
                .font(.system(size: 11))
                .frame(height: 14)
                .accessibilityAddTraits(.isHeader)

            segments
                .padding(.top, 24)

            VStack(alignment: .leading, spacing: 0) {
                documentAction("Open a local file or project…", subtitle: "Open a Typst file or a project folder.") {
                    model.openPanel()
                }

                HStack(spacing: 9) {
                    Text("Template")
                        .font(.system(size: 11))
                        .foregroundStyle(WelcomeColor.muted)
                        .padding(.leading, 3)
                        .frame(width: 54, alignment: .leading)
                        .accessibilityHidden(true)
                    WelcomeTemplatePicker(templates: catalog.templates, selection: $templateID)
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                }
                .padding(.top, 16)

                templateTools
                    .padding(.top, 3)
                createFromTemplate
                    .padding(.top, 5)
            }
            .disabled(model.loadingProject || model.downloadingTemplateProject)
            .padding(.leading, 19)
            .padding(.trailing, 15)
            .padding(.top, 11)
        }
        .frame(maxWidth: .infinity)
    }

    private var segments: some View {
        HStack(spacing: 0) {
            segment("Documents", width: 78, selected: true) { filterFocused = false }
            segment("Settings", width: 63) { model.presentsSettings = true }
            Rectangle()
                .fill(WelcomeColor.line)
                .frame(width: 1 / displayScale, height: 12)
                .accessibilityHidden(true)
            segment("About", width: 57) {
                NSApp.orderFrontStandardAboutPanel(options: [
                    .applicationName: "Quillframe",
                    .applicationVersion: Self.version
                ])
            }
        }
        .padding(1)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(.white.opacity(0.09), lineWidth: 1 / displayScale)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }

    private func segment(_ label: String, width: CGFloat, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? .white : WelcomeColor.text)
                .frame(width: width, height: 20)
                .background(selected ? WelcomeColor.blue : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(WelcomeButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func documentAction(_ title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 12)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(WelcomeColor.muted)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(WelcomeButtonStyle())
        .padding(.horizontal, -4)
    }

    private var filteredRecents: [RecentWorkspace] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return preferences.recent }
        return preferences.recent.filter {
            $0.title.localizedStandardContains(query) || $0.url.path(percentEncoded: false).localizedStandardContains(query)
        }
    }

    private var recentPane: some View {
        VStack(spacing: 0) {
            Text("Recent Documents")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .frame(height: 24)
                .background(WelcomeColor.blue, in: RoundedRectangle(cornerRadius: 3))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
                .overlay(alignment: .trailing) {
                    if model.loadingProject {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 10)
                            .accessibilityLabel("Opening document")
                    }
                }
                .frame(height: 39, alignment: .top)
            hairline(vertical: false)

            if !model.recoveryRecords.isEmpty {
                Menu {
                    ForEach(model.recoveryRecords) { record in
                        Menu("\(record.sourceName) · \(record.updatedAt.formatted(date: .abbreviated, time: .shortened))") {
                            Button("Open as Unsaved Copy") { model.recover(record) }
                            Button("Delete Recovery Copy…", role: .destructive) { dismissingDraft = record }
                        }
                    }
                } label: {
                    Label("Recover Drafts (\(model.recoveryRecords.count))", systemImage: "clock.arrow.circlepath")
                }
                .disabled(model.loadingProject)
                .padding(8)
                .alert("Delete recovery copy?", isPresented: Binding(get: { dismissingDraft != nil },
                    set: { if !$0 { dismissingDraft = nil } }), presenting: dismissingDraft) { record in
                    Button("Delete Copy", role: .destructive) { model.dismissRecovery(record) }
                    Button("Cancel", role: .cancel) {}
                } message: { record in
                    Text("The recovered changes to \(record.sourceName) will be permanently deleted.")
                }
            }
            if let message = model.recoveryStoreMessage {
                Text(message).font(.caption).foregroundStyle(StudioColor.amber).padding(6)
            }
            let recents = filteredRecents
            if recents.isEmpty {
                emptyRecents
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(recents) { item in
                            recentRow(item)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                }
                .frame(maxHeight: .infinity)
            }

            filterField
                .padding(4)
        }
    }

    private var emptyRecents: some View {
        VStack(spacing: 7) {
            if preferences.recent.isEmpty {
                Text("No recent documents")
                    .font(.system(size: 12))
                    .foregroundStyle(WelcomeColor.muted)
                Button("Open the Typst sample") { model.openTemplate(.studio) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(WelcomeColor.blue)
                    .disabled(model.loadingProject)
            } else {
                Text("No matching documents")
                    .font(.system(size: 12))
                    .foregroundStyle(WelcomeColor.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func recentRow(_ item: RecentWorkspace) -> some View {
        Button { model.openWorkspace(item.url) } label: {
            HStack(spacing: 9) {
                Image(systemName: item.url.hasDirectoryPath || item.url.pathExtension.lowercased() != "typ" ? "folder" : "doc")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(WelcomeColor.muted)
                    .frame(width: 25)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Group {
                        if let date = modificationDates[item.url] {
                            Text("Last Modified \(date.formatted(date: .abbreviated, time: .shortened))")
                        } else {
                            Text("Last Opened \(item.lastOpened.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(WelcomeColor.muted)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(WelcomeButtonStyle())
        .disabled(model.loadingProject)
        .help(item.url.path(percentEncoded: false))
        .contextMenu {
            Button("Remove from Recent Documents") { preferences.forget(item.url) }
        }
    }

    private var filterField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(WelcomeColor.muted)
                .accessibilityHidden(true)
            TextField("Filter recent documents", text: $filter, prompt: Text("Filter").foregroundStyle(WelcomeColor.muted))
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .focused($filterFocused)
            if !filter.isEmpty {
                Button {
                    filter = ""
                    filterFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(WelcomeColor.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 23)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(filterFocused ? WelcomeColor.blue.opacity(0.85) : .white.opacity(0.09), lineWidth: 1 / displayScale)
                .allowsHitTesting(false)
        }
    }

    private func hairline(vertical: Bool) -> some View {
        Rectangle()
            .fill(WelcomeColor.line)
            .frame(width: vertical ? 1 / displayScale : nil, height: vertical ? nil : 1 / displayScale)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func loadModificationDates(for urls: [URL]) async {
        let lookup = Task.detached(priority: .utility) {
            var dates: [URL: Date] = [:]
            for url in urls {
                guard !Task.isCancelled else { break }
                // Use a fresh URL value rather than carrying any cached NSURL resource values.
                let path = URL(fileURLWithPath: url.path(percentEncoded: false), isDirectory: url.hasDirectoryPath)
                if let metadata = try? path.resourceValues(forKeys: [.contentModificationDateKey]) {
                    dates[url] = metadata.contentModificationDate
                }
            }
            return dates
        }
        let dates = await withTaskCancellationHandler {
            await lookup.value
        } onCancel: {
            lookup.cancel()
        }
        guard !Task.isCancelled else { return }
        modificationDates = dates
    }
}

private enum WelcomeColor {
    static let text = StudioColor.color(0xdededf)
    static let muted = StudioColor.color(0x808085)
    static let emblem = StudioColor.color(0xb9b9bd)
    static let line = Color.white.opacity(0.12)
    static let blue = Color(nsColor: .systemBlue)
}

private struct WelcomeTemplatePicker: NSViewRepresentable {
    let templates: [DocumentTemplate]
    @Binding var selection: String
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        control.controlSize = .small
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel("Template")
        control.target = context.coordinator
        control.action = #selector(Coordinator.selectTemplate(_:))
        return control
    }

    func updateNSView(_ control: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        control.isEnabled = isEnabled
        if control.itemArray.compactMap({ $0.representedObject as? String }) != templates.map(\.id)
            || control.itemArray.map(\.title) != templates.map(\.name) {
            control.removeAllItems()
            for template in templates {
                control.addItem(withTitle: template.name)
                control.lastItem?.representedObject = template.id
                control.lastItem?.toolTip = template.detail
            }
        }
        let index = templates.firstIndex(where: { $0.id == selection }) ?? 0
        if control.indexOfSelectedItem != index { control.selectItem(at: index) }
    }

    final class Coordinator: NSObject {
        var selection: Binding<String>

        init(selection: Binding<String>) {
            self.selection = selection
        }

        @objc func selectTemplate(_ sender: NSPopUpButton) {
            if let id = sender.selectedItem?.representedObject as? String {
                selection.wrappedValue = id
            }
        }
    }
}

private struct WelcomeButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @StudioState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.white.opacity(configuration.isPressed ? 0.13 : hovered && isEnabled ? 0.07 : 0),
                        in: RoundedRectangle(cornerRadius: 4))
            .opacity(isEnabled ? 1 : 0.55)
            .onHover { hovered = $0 }
    }
}

private struct WelcomeEmblem: View {
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 150
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * unit, y: y * unit) }
            func outlinedRect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat) -> Path {
                Path(roundedRect: CGRect(x: x * unit, y: y * unit, width: width * unit, height: height * unit), cornerRadius: radius * unit)
            }
            func stroke(_ path: Path, width: CGFloat = 1.65, opacity: Double = 1) {
                context.stroke(path, with: .color(WelcomeColor.emblem.opacity(opacity)),
                               style: StrokeStyle(lineWidth: width * unit, lineCap: .round, lineJoin: .round))
            }
            func lines(_ points: [(CGFloat, CGFloat)], width: CGFloat = 1.65, opacity: Double = 1) {
                guard let first = points.first else { return }
                stroke(Path { path in
                    path.move(to: point(first.0, first.1))
                    for (x, y) in points.dropFirst() { path.addLine(to: point(x, y)) }
                }, width: width, opacity: opacity)
            }

            // Back sheet, folded front sheet, and the platen beneath the paper.
            stroke(outlinedRect(1.5, 1.5, 147, 147, radius: 15), width: 1.35, opacity: 0.62)
            lines([(53, 28), (53, 21), (104, 21), (104, 77)], opacity: 0.57)
            lines([(45, 77), (45, 28), (86, 28), (97, 39), (97, 77)])
            lines([(86, 28), (86, 39), (97, 39)], width: 1.35)
            lines([(54, 47), (88, 47)], width: 1.2, opacity: 0.72)
            lines([(54, 55), (88, 55)], width: 1.2, opacity: 0.72)
            lines([(54, 63), (75, 63)], width: 1.2, opacity: 0.72)
            stroke(outlinedRect(31, 77, 88, 8, radius: 3.5))
            lines([(25, 81), (31, 81)])
            lines([(119, 81), (125, 81)])

            let chassis = Path { path in
                path.move(to: point(37, 85))
                path.addLine(to: point(113, 85))
                path.addQuadCurve(to: point(119, 89), control: point(117, 85))
                path.addLine(to: point(131, 111))
                path.addQuadCurve(to: point(132, 116), control: point(132, 113))
                path.addLine(to: point(132, 124))
                path.addQuadCurve(to: point(127, 129), control: point(132, 129))
                path.addLine(to: point(23, 129))
                path.addQuadCurve(to: point(18, 124), control: point(18, 129))
                path.addLine(to: point(18, 116))
                path.addQuadCurve(to: point(19, 111), control: point(18, 113))
                path.addLine(to: point(31, 89))
                path.addQuadCurve(to: point(37, 85), control: point(33, 85))
                path.closeSubpath()
            }
            stroke(chassis)
            lines([(18, 116), (132, 116)], width: 1.35)
            for column in 0..<7 {
                let x = CGFloat(column) * 11
                stroke(outlinedRect(38 + x, 92, 8, 5, radius: 1.1), width: 1.12)
                stroke(outlinedRect(35 + x, 101, 8, 5, radius: 1.1), width: 1.12)
            }
            stroke(outlinedRect(112, 101, 7, 5, radius: 1.1), width: 1.12)
            lines([(55, 111), (95, 111)], width: 1.25)
            lines([(32, 129), (32, 133), (46, 133), (46, 129)], width: 1.35)
            lines([(104, 129), (104, 133), (118, 133), (118, 129)], width: 1.35)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
