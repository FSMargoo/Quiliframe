import AppKit
import QuillframeEditor
import SwiftUI

struct StudioRootView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences

    var body: some View {
        VStack(spacing: 0) {
            WindowToolbar(model: model, preferences: preferences)
                .frame(height: StudioMetrics.titlebarHeight)
            StudioDivider()
            WorkbenchView(model: model, preferences: preferences)
        }
        .ignoresSafeArea()
        .foregroundStyle(StudioColor.text)
        .tint(StudioColor.accent)
        .preferredColorScheme(.dark)
        .modifier(StudioWindowOverlays(model: model, preferences: preferences, welcome: false))
    }
}

struct StudioWelcomeRoot: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences

    var body: some View {
        WelcomeView(model: model, preferences: preferences)
            .background(StudioColor.color(0x242429).opacity(0.34).allowsHitTesting(false))
            .ignoresSafeArea()
            .foregroundStyle(StudioColor.text)
            .tint(StudioColor.accent)
            .preferredColorScheme(.dark)
            .modifier(StudioWindowOverlays(model: model, preferences: preferences, welcome: true))
    }
}

private struct StudioWindowOverlays: ViewModifier {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences
    let welcome: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { model.presentsWelcome == welcome && model.presentsSettings },
                                        set: { if model.presentsWelcome == welcome { model.presentsSettings = $0 } })) {
                StudioSettingsView(model: model, preferences: preferences)
                    .preferredColorScheme(.dark)
            }
            .overlay(alignment: .bottom) {
                if let toast = model.toastMessage, !welcome {
                    Label(toast.text, systemImage: toast.icon)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .studioOutline(14)
                        .padding(.bottom, 12)
                        .accessibilityElement(children: .combine)
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct WindowToolbar: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var layoutSelection

    var body: some View {
        HStack(spacing: 9) {
            // The traffic lights are the window's real AppKit buttons.
            Color.clear.frame(width: 72).accessibilityHidden(true).allowsHitTesting(false)
            toolbarGroup(spacing: 2) {
                StudioIconButton(symbol: "sidebar.left", title: model.sidebarVisible ? "Hide sidebar" : "Show sidebar",
                                 selected: model.sidebarVisible, size: 30, glyphSize: 17) { model.sidebarVisible.toggle() }
                    .accessibilityAddTraits(model.sidebarVisible ? .isSelected : [])
                StudioIconButton(symbol: "gearshape.2.fill", title: "Typeset now", size: 30, glyphSize: 16) { model.requestCompile() }
                    .disabled(!model.hasDocuments)
                Button { preferences.settings.liveTypesetting.toggle() } label: {
                    Text(preferences.settings.liveTypesetting ? "LIVE" : "MANUAL")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(preferences.settings.liveTypesetting ? StudioColor.text : StudioColor.muted)
                        .frame(minWidth: 52).frame(height: 30)
                }
                .buttonStyle(StudioButtonStyle())
                .accessibilityLabel(preferences.settings.liveTypesetting ? "Live typesetting" : "Manual typesetting")
                .help("Switch between live and manual typesetting")
                verticalRule
                Text("Typst").font(.system(size: 12, weight: .medium)).foregroundStyle(StudioColor.secondary)
                    .padding(.horizontal, 3)
                    .help(model.engineVersion.map { "Typst \($0)" } ?? "Typst")
                verticalRule
                StudioIconButton(symbol: "slider.vertical.3", title: "Settings", size: 27, glyphSize: 15) { model.presentsSettings = true }
                verticalRule
                StudioIconButton(symbol: statusGlyph, title: model.typesetStatus.label, size: 28, glyphSize: 15.5, tint: statusColor) {
                    model.sidebarVisible = true
                    model.navigator = .issues
                }
                .help(statusHelp)
            }
            TitlebarDragSurface()
                .frame(minWidth: 4, maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true).layoutPriority(-1)
            ExportLauncher(model: model)
            toolbarGroup(spacing: 1) {
                layout(.editor, symbol: "rectangle")
                layout(.split, symbol: "rectangle.split.2x1")
                layout(.preview, symbol: "rectangle.fill")
            }
            .animation(StudioMotion.panes(reduced: reduceMotion), value: model.layout)
            toolbarGroup(spacing: 1) {
                StudioIconButton(symbol: "chevron.left", title: "Previous tab", size: 29, glyphSize: 13) { moveTab(-1) }
                    .disabled(tabIndex <= 0)
                StudioIconButton(symbol: "chevron.right", title: "Next tab", size: 29, glyphSize: 13) { moveTab(1) }
                    .disabled(tabIndex + 1 >= model.documents.count)
                StudioIconButton(symbol: "rectangle.badge.plus", title: model.root == nil ? "Open start window" : "New file in project", size: 30, glyphSize: 16) {
                    if model.root != nil { model.addProjectFile() }
                    else { model.presentsWelcome = true }
                }
            }
        }
        .padding(.trailing, 10)
        .background(StudioColor.color(0x1f2129).opacity(0.66).allowsHitTesting(false))
    }

    private var tabIndex: Int { model.documents.firstIndex { $0.id == model.activeDocumentID } ?? 0 }

    private func moveTab(_ delta: Int) {
        let index = tabIndex + delta
        guard model.documents.indices.contains(index) else { return }
        model.setActive(model.documents[index].id)
    }

    private func toolbarGroup<Content: View>(spacing: CGFloat = 0, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: spacing, content: content)
            .padding(.horizontal, 3).frame(height: 34)
            .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            .studioOutline(9, color: Color.white.opacity(0.10))
    }

    private var verticalRule: some View { StudioDivider(vertical: true).frame(height: 13) }

    private func layout(_ value: WorkspaceLayout, symbol: String) -> some View {
        let selected = model.layout == value
        return StudioIconButton(symbol: symbol, title: value.rawValue, size: 30, glyphSize: 17,
                                tint: selected ? StudioColor.text : StudioColor.secondary) {
            model.setLayout(value)
        }
        .background {
            if selected {
                RoundedRectangle(cornerRadius: StudioMetrics.buttonRadius, style: .continuous).fill(Color.white.opacity(0.15))
                    .matchedGeometryEffect(id: "layout", in: layoutSelection)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var statusGlyph: String {
        switch model.typesetStatus {
        case .success: model.issueCount == 0 ? "checkmark.circle" : "exclamationmark.circle"
        case .failed, .unavailable: "exclamationmark.circle"
        case .scheduled, .compiling: "circle.dotted"
        case .outdated: "clock"
        case .idle: "circle"
        }
    }

    private var statusColor: Color {
        switch model.typesetStatus {
        case .success: model.issueCount == 0 ? StudioColor.green : StudioColor.amber
        case .failed, .unavailable: StudioColor.red
        default: StudioColor.muted
        }
    }

    private var statusHelp: String {
        if case let .success(ms) = model.typesetStatus { return "Typeset in \(Int(ms.rounded())) ms · Click for issues" }
        return model.typesetStatus.label
    }
}

private struct TitlebarDragSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window?.miniaturize(nil)
                case "None": break
                default: window?.performZoom(nil)
                }
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

private struct WorkbenchView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StudioState private var sidebarWidth = StudioMetrics.sidebarWidth
    @StudioState private var splitFraction: CGFloat = 0.485
    @StudioState private var sidebarDragStart: CGFloat?
    @StudioState private var splitDragStart: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let whole = geometry.size.width
            // Preserve space for both editors at the minimum window size, without
            // squeezing the navigator's icon rail or truncating its tab labels.
            let sidebarLimit = max(0, min(370, whole * 0.32, whole - 486))
            let sidebarFloor = min(StudioMetrics.sidebarMinimumWidth, sidebarLimit)
            let expandedSidebar = min(max(sidebarWidth, sidebarFloor), sidebarLimit)
            let sidebar = model.sidebarVisible ? expandedSidebar : 0
            let available = max(0, whole - (model.sidebarVisible ? sidebar + 3 : 0) - (model.layout == .split ? 3 : 0))
            let editorWidth = model.layout == .split ? min(max(240, available * splitFraction), max(0, available - 240))
                : model.layout == .editor ? available : 0
            let previewWidth = max(0, available - editorWidth)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: sidebar).allowsHitTesting(false).accessibilityHidden(true)
                    SplitHandle(title: "Sidebar width") { delta in
                        if sidebarDragStart == nil { sidebarDragStart = sidebar }
                        sidebarWidth = min(max(sidebarFloor, (sidebarDragStart ?? sidebar) + delta), sidebarLimit)
                    } end: { sidebarDragStart = nil } reset: { sidebarWidth = StudioMetrics.sidebarWidth }
                        .frame(width: model.sidebarVisible ? 3 : 0).clipped()
                        .allowsHitTesting(model.sidebarVisible).accessibilityHidden(!model.sidebarVisible)
                    editorPane
                        .frame(width: model.layout == .preview ? 340 : editorWidth)
                        .frame(width: editorWidth, alignment: .leading)
                        .clipped().opacity(model.layout == .preview ? 0 : 1)
                        .allowsHitTesting(model.layout != .preview).accessibilityHidden(model.layout == .preview)
                    SplitHandle(title: "Editor and preview split") { delta in
                        if splitDragStart == nil { splitDragStart = editorWidth }
                        guard available > 0 else { return }
                        splitFraction = max(0, min(1, ((splitDragStart ?? editorWidth) + delta) / available))
                    } end: { splitDragStart = nil } reset: { splitFraction = 0.485 }
                        .frame(width: model.layout == .split ? 3 : 0).clipped()
                        .allowsHitTesting(model.layout == .split).accessibilityHidden(model.layout != .split)
                    PreviewPane(model: model, preferences: preferences, commands: model.preview)
                        .frame(width: model.layout == .editor ? 340 : previewWidth)
                        .frame(width: previewWidth, alignment: .leading)
                        .clipped().opacity(model.layout == .editor ? 0 : 1)
                        .allowsHitTesting(model.layout != .editor).accessibilityHidden(model.layout == .editor)
                }
                // Native text and PDF layout move to the final width once. Only
                // the sidebar surface slides, rather than refitting both editors.
                NavigatorView(model: model)
                    .frame(width: expandedSidebar, height: geometry.size.height)
                    .background(StudioColor.color(0x263238).opacity(0.37))
                    .offset(x: model.sidebarVisible ? 0 : -expandedSidebar)
                    .animation(StudioMotion.panes(reduced: reduceMotion), value: model.sidebarVisible)
                    .allowsHitTesting(model.sidebarVisible)
                    .accessibilityHidden(!model.sidebarVisible)
            }
            .frame(width: whole, height: geometry.size.height)
            .clipped()
        }
    }

    private var editorPane: some View {
        VStack(spacing: 0) {
            EditorTabs(model: model)
            StudioDivider()
            if let document = model.activeDocument {
                CodeEditor(
                    documentID: document.id,
                    text: Binding(get: { model.text(for: document.id) }, set: { model.edit($0, in: document.id) }),
                    jump: model.layout == .preview || model.presentsWelcome ? nil : model.jump,
                    fontSize: CGFloat(preferences.settings.fontSize),
                    wrapsLines: preferences.settings.wrapsLines,
                    diagnostics: model.editorDiagnostics(for: document),
                    focusRequest: model.layout == .preview || model.presentsWelcome ? nil : model.editorFocusRequest,
                    completionProvider: { [weak model] query in
                        guard let model else { return [] }
                        return try await model.completions(for: query)
                    }
                ) { position in model.reportSelection(position, in: document.id) }
            } else {
                StudioEmpty(symbol: "doc.text", title: "No document", detail: "Open a Typst file to get started.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(StudioColor.editor)
    }
}

private struct SplitHandle: View {
    let title: String
    let drag: (CGFloat) -> Void
    let end: () -> Void
    let reset: () -> Void
    @StudioState private var hovering = false

    var body: some View {
        StudioColor.color(0x343438)
            .overlay { Rectangle().fill(hovering ? StudioColor.accent : StudioColor.hairline).frame(width: 0.5) }
            .frame(width: 3)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag($0.translation.width) }.onEnded { _ in end() })
            .onTapGesture(count: 2, perform: reset)
            .onHover {
                guard hovering != $0 else { return }
                hovering = $0
                if $0 { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .onDisappear { if hovering { NSCursor.pop(); hovering = false } }
            .accessibilityLabel(title)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: drag(20); end()
                case .decrement: drag(-20); end()
                @unknown default: break
                }
            }
    }
}

private struct EditorTabs: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var currentTab

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(model.documents) { file in tab(file).id(file.id) }
                    }
                    .padding(.leading, 3)
                }
                .scrollIndicators(.hidden)
                .onChange(of: model.activeDocumentID) { _, id in
                    if let id { withAnimation(StudioMotion.panes(reduced: reduceMotion)) { proxy.scrollTo(id) } }
                }
            }
            StudioDivider(vertical: true).frame(height: 15)
            StudioIconButton(symbol: "scope", title: "Reveal source in PDF", size: 27, glyphSize: 14) { model.synchronizeToPreview() }
                .disabled(!model.isPreviewCurrent)
        }
        .frame(height: StudioMetrics.panelBarHeight)
        .background(StudioColor.color(0x232323))
        .animation(StudioMotion.panes(reduced: reduceMotion), value: model.activeDocumentID)
    }

    private func tab(_ file: OpenDocument) -> some View {
        let selected = file.id == model.activeDocumentID
        return HStack(spacing: 0) {
            Button { model.setActive(file.id) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text").font(.system(size: 10)).foregroundStyle(StudioColor.muted)
                    Text(file.name).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(selected ? StudioColor.text : StudioColor.muted)
                        .lineLimit(1).truncationMode(.middle)
                    if file.isDirty { Circle().fill(StudioColor.secondary).frame(width: 4, height: 4) }
                }
                .padding(.horizontal, 5).frame(height: StudioMetrics.panelBarHeight).contentShape(Rectangle())
            }
            .buttonStyle(StudioButtonStyle(radius: 0))
            .accessibilityLabel(file.isDirty ? "\(file.name), unsaved" : file.name)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(file.path.relativePath)
            if model.documents.count > 1 {
                StudioIconButton(symbol: "xmark", title: "Close \(file.name)", size: 13, glyphSize: 6.5) { model.closeTab(file.id) }
                StudioDivider(vertical: true).frame(height: 12)
            }
        }
        .frame(maxWidth: 170)
        .background {
            if selected && model.documents.count > 1 {
                RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.09))
                    .matchedGeometryEffect(id: "active-source", in: currentTab)
            }
        }
        .contextMenu {
            Button("Close Tab") { model.closeTab(file.id) }
            if file.path != model.entry { Button("Use as Typeset Entry") { model.useAsEntry(file.path) } }
        }
    }
}

private struct PreviewPane: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences
    @ObservedObject var commands: PreviewCommands
    @StudioState private var targetPage = ""
    @StudioState private var choosingPage = false
    @StudioState private var browsingPages = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            StudioDivider()
            ZStack(alignment: .topTrailing) {
                StudioColor.preview
                PDFCanvas(snapshot: model.pdf, active: model.layout != .editor && !model.presentsWelcome,
                          commands: commands, onSourceClick: model.synchronizeToSource)
                if model.pdf == nil {
                    VStack(spacing: 9) {
                        if model.typesetStatus == .compiling { ProgressView().controlSize(.small) }
                        StudioEmpty(symbol: model.issueCount == 0 ? "doc.richtext" : "exclamationmark.triangle",
                                    title: model.typesetStatus.label,
                                    detail: model.issueCount == 0 ? "Press ⌘ Return to typeset." : "Open the issues navigator for details.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            controls(extended: true)
            controls(extended: false)
        }
        .frame(height: StudioMetrics.panelBarHeight)
        .background(StudioColor.color(0x232323))
    }

    private func controls(extended: Bool) -> some View {
        HStack(spacing: 1) {
            StudioIconButton(symbol: "square.grid.3x3", title: "Pages", size: 20, glyphSize: 12) { browsingPages = true }
                .disabled(commands.pageCount == 0)
                .popover(isPresented: $browsingPages, arrowEdge: .bottom) { pageList }
            StudioIconButton(symbol: "minus.magnifyingglass", title: "Zoom out", size: 20, glyphSize: 13) { commands.request(.zoomOut) }
                .disabled(commands.pageCount == 0)
            Button { commands.request(.fit) } label: {
                Text(commands.pageCount == 0 ? "—" : "\(commands.zoomPercent)%")
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(StudioColor.secondary).frame(minWidth: 28).frame(height: 21)
            }
            .buttonStyle(StudioButtonStyle())
            .help("Fit to preview width")
            .accessibilityLabel("Fit to preview width")
            .disabled(commands.pageCount == 0)
            StudioIconButton(symbol: "plus.magnifyingglass", title: "Zoom in", size: 20, glyphSize: 13) { commands.request(.zoomIn) }
                .disabled(commands.pageCount == 0)
            rule
            if extended {
                StudioIconButton(symbol: "chevron.left.2", title: "First page", size: 19, glyphSize: 12) { commands.request(.page(1)) }
                    .disabled(commands.currentPage <= 1)
            }
            StudioIconButton(symbol: "chevron.left", title: "Previous page", size: 19, glyphSize: 12) { commands.request(.previous) }
                .disabled(commands.currentPage <= 1)
            Spacer(minLength: 1)
            pageJump
            Spacer(minLength: 1)
            StudioIconButton(symbol: "chevron.right", title: "Next page", size: 19, glyphSize: 12) { commands.request(.next) }
                .disabled(commands.currentPage >= commands.pageCount)
            if extended {
                StudioIconButton(symbol: "chevron.right.2", title: "Last page", size: 19, glyphSize: 12) { commands.request(.page(commands.pageCount)) }
                    .disabled(commands.currentPage >= commands.pageCount)
                rule
                StudioIconButton(symbol: "arrow.left.arrow.right.square", title: "Sync source to PDF", size: 19, glyphSize: 12) { model.synchronizeToPreview() }
                    .disabled(!model.isPreviewCurrent)
                StudioIconButton(symbol: "arrow.up.right.square", title: "Export typeset PDF", size: 19, glyphSize: 12) { model.exportPDF() }
                    .disabled(!model.canExport)
                StudioIconButton(symbol: "rectangle.on.rectangle", title: model.layout == .preview ? "Return to split view" : "Preview only", size: 19, glyphSize: 12) {
                    model.setLayout(model.layout == .preview ? .split : .preview)
                }
                StudioIconButton(symbol: preferences.settings.liveTypesetting ? "pause.fill" : "play.fill", title: "Toggle live typesetting", size: 19, glyphSize: 11) {
                    preferences.settings.liveTypesetting.toggle()
                }
            }
            Menu {
                Button("Fit to Width") { commands.request(.fit) }
                Button("Go to Page…") { preparePageJump() }
                Button("Export PDF…") { model.exportPDF() }.disabled(!model.canExport)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(StudioColor.secondary).frame(width: 20, height: 20)
                    .accessibilityLabel("PDF options")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 2)
    }

    private var rule: some View { StudioDivider(vertical: true).frame(height: 11).padding(.horizontal, 1) }

    private var pageJump: some View {
        Button(action: preparePageJump) {
            Text(commands.pageCount == 0 ? "No Pages" : "Page \(commands.currentPage) of \(commands.pageCount)")
                .font(.system(size: 11, weight: .medium)).monospacedDigit().fixedSize()
                .foregroundStyle(StudioColor.secondary).padding(.horizontal, 5).frame(height: 21)
        }
        .buttonStyle(StudioButtonStyle())
        .disabled(commands.pageCount == 0)
        .help("Go to page")
        .popover(isPresented: $choosingPage, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Go to Page").font(.headline)
                HStack {
                    TextField("Page number", text: $targetPage).frame(width: 72).onSubmit(goToPage)
                    Button("Go", action: goToPage).keyboardShortcut(.defaultAction)
                }
            }.padding(12)
        }
    }

    private var pageList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(0..<commands.pageCount, id: \.self) { index in
                    Button {
                        commands.request(.page(index + 1))
                        browsingPages = false
                    } label: {
                        Label("Page \(index + 1)", systemImage: index + 1 == commands.currentPage ? "doc.fill" : "doc")
                            .font(.system(size: 11)).padding(4).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(StudioButtonStyle())
                }
            }.padding(5)
        }.frame(width: 96, height: min(244, CGFloat(commands.pageCount) * 22 + 10))
    }

    private func preparePageJump() {
        guard commands.pageCount > 0 else { return }
        targetPage = "\(commands.currentPage)"
        choosingPage = true
    }

    private func goToPage() {
        guard let number = Int(targetPage), number > 0, number <= commands.pageCount else { return }
        commands.request(.page(number))
        choosingPage = false
    }
}
