import QuillframeEditor
import QuillframeWorkspace
import SwiftUI

private enum NavigatorMetrics {
    static let font: CGFloat = 14
    static let detail: CGFloat = 12
    static let row: CGFloat = 29
    static let icon: CGFloat = 14
    static let iconColumn: CGFloat = 20
    static let indent: CGFloat = 12
    static let control: CGFloat = 30
    static let railButton: CGFloat = 34
    static let railHeight: CGFloat = 44
    static let inset: CGFloat = 8
}

struct NavigatorView: View {
    @Bindable var model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StudioState private var tree: [FileNode] = []
    @StudioState private var fileRows: [FileRow] = []
    @StudioState private var collapsedFolders: Set<String> = []
    @StudioState private var collapsedHeadings: Set<Int> = []
    @StudioState private var contentsCollapsed = false
    @StudioState private var showsSubfiles = false
    @StudioState private var outlineFilter = ""
    @StudioState private var issueFilter = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            rail
            Group {
                switch model.navigator {
                case .outline: outlineNavigator
                case .files: fileNavigator
                case .search: searchNavigator
                case .issues: issueNavigator
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transition(.opacity)
            .animation(StudioMotion.selection(reduced: reduceMotion), value: model.navigator)
            footer
        }
        .task(id: FileList(session: model.sessionID, paths: model.files, filter: model.fileFilter)) {
            await updateTree()
        }
        .onChange(of: collapsedFolders) { _, _ in updateRows() }
        .onChange(of: model.activeDocumentID) { _, _ in collapsedHeadings.removeAll() }
        .onChange(of: model.sessionID) { _, _ in
            tree = []
            fileRows = []
            collapsedFolders.removeAll()
            collapsedHeadings.removeAll()
            contentsCollapsed = false
            showsSubfiles = false
            outlineFilter = ""
            issueFilter = ""
        }
        .onChange(of: model.searchFocusRequest) { _, _ in searchFocused = true }
    }

    private var rail: some View {
        HStack(spacing: 3) {
            railButton("rectangle.inset.filled", title: "Document Structure",
                       selected: model.navigator == .outline && !showsSubfiles) { showOutline(subfiles: false) }
            railButton("doc.on.doc", title: "Show Subfiles in Navigator",
                       selected: model.navigator == .outline && showsSubfiles) { showOutline(subfiles: true) }
            railButton("folder", title: "Project Files", selected: model.navigator == .files) { model.navigator = .files }
            railButton("doc.text.magnifyingglass", title: "Find in Current File",
                       selected: model.navigator == .search && !model.searchEntireProject) { model.showFind(project: false) }
            railButton("magnifyingglass", title: "Find in Project",
                       selected: model.navigator == .search && model.searchEntireProject) { model.showFind(project: true) }
            railButton("exclamationmark.triangle", title: "Typeset Issues", selected: model.navigator == .issues,
                       badge: model.issueCount > 0) { model.navigator = .issues }
        }
        .frame(maxWidth: .infinity)
        .frame(height: NavigatorMetrics.railHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigator modes")
    }

    private func railButton(_ symbol: String, title: String, selected: Bool, badge: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(selected ? Color.white : StudioColor.secondary)
                .frame(width: NavigatorMetrics.railButton, height: NavigatorMetrics.railButton)
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle().fill(StudioColor.amber).frame(width: 5, height: 5)
                            .offset(x: -2, y: 2).accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(StudioButtonStyle(kind: selected ? .selected : .subtle))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func showOutline(subfiles: Bool) {
        showsSubfiles = subfiles
        model.navigator = .outline
    }

    private var outlineNavigator: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text("Words")
                Text(model.wordCount, format: .number).monospacedDigit()
            }
            .font(.system(size: NavigatorMetrics.detail))
            .foregroundStyle(StudioColor.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 22)
            .accessibilityElement(children: .combine)
            rule
            HStack(spacing: 4) {
                paneTab("Structure", selected: !showsSubfiles) { showsSubfiles = false }
                    .accessibilityIdentifier("navigator.structure")
                paneTab("Subfiles", selected: showsSubfiles) { showsSubfiles = true }
                    .accessibilityIdentifier("navigator.subfiles")
            }
            .padding(3)
            .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .studioOutline(9, color: .white.opacity(0.09))
            .padding(.horizontal, NavigatorMetrics.inset)
            .padding(.top, 7).padding(.bottom, 8)
            Group {
                if showsSubfiles { subfiles }
                else { documentStructure }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transition(.opacity)
            .animation(StudioMotion.selection(reduced: reduceMotion), value: showsSubfiles)
        }
    }

    private var documentStructure: some View {
        let query = outlineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = !query.isEmpty
        let expanded = !contentsCollapsed || filtering
        let rows = visibleOutline(matching: query)
        let activeLine = model.activeOutlineLine
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                Button { contentsCollapsed.toggle() } label: {
                    HStack(spacing: 5) {
                        chevron(closed: !expanded)
                        rowIcon("list.bullet.indent")
                        Text("Table of Contents").font(.system(size: NavigatorMetrics.font, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 3)
                        countText(filtering ? rows.count : model.outline.count)
                    }
                    .padding(.horizontal, 5)
                    .frame(height: NavigatorMetrics.row)
                }
                .buttonStyle(StudioButtonStyle())
                .disabled(filtering)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded {
                    if !filtering {
                        outlineBoundary("Begin Document", symbol: "hourglass", jump: EditorJump(line: 1))
                    }
                    ForEach(rows) { row in headingRow(row, filtering: filtering, selected: activeLine == row.item.line) }
                    if filtering && rows.isEmpty {
                        Text("No matching headings").font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.muted)
                            .padding(.leading, 24).frame(height: NavigatorMetrics.row)
                    }
                    if !filtering {
                        // The editor clamps jump positions to the last line and column.
                        outlineBoundary("End Document", symbol: "hourglass.bottomhalf.filled",
                                        jump: EditorJump(line: .max, column: .max))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, NavigatorMetrics.inset)
        }
    }

    private func outlineBoundary(_ title: String, symbol: String, jump: EditorJump) -> some View {
        Button { model.apply(jump) } label: {
            HStack(spacing: 4) {
                rowIcon(symbol)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.system(size: NavigatorMetrics.font))
            .padding(.leading, 17).padding(.trailing, 5)
            .frame(height: NavigatorMetrics.row)
        }
        .buttonStyle(StudioButtonStyle())
        .help("Jump to \(title.lowercased())")
    }

    private func headingRow(_ row: NavigatorOutlineRow, filtering: Bool, selected: Bool) -> some View {
        let item = row.item
        let collapsed = collapsedHeadings.contains(item.id) && !filtering
        return HStack(spacing: 0) {
            if row.hasChildren && !filtering {
                Button {
                    if collapsed { collapsedHeadings.remove(item.id) }
                    else { collapsedHeadings.insert(item.id) }
                } label: {
                    chevron(closed: collapsed).frame(width: 18, height: NavigatorMetrics.row)
                }
                .buttonStyle(StudioButtonStyle())
                .accessibilityLabel("\(collapsed ? "Expand" : "Collapse") \(item.title)")
            } else {
                Color.clear.frame(width: 18).accessibilityHidden(true)
            }
            Button { model.apply(EditorJump(line: item.line, column: item.column, length: item.length)) } label: {
                HStack(spacing: 4) {
                    Text("§")
                        .font(.system(size: NavigatorMetrics.icon))
                        .foregroundStyle(StudioColor.secondary)
                        .frame(width: NavigatorMetrics.iconColumn)
                        .accessibilityHidden(true)
                    Text(item.title).font(.system(size: NavigatorMetrics.font)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.trailing, 6)
                .frame(height: NavigatorMetrics.row)
            }
            .buttonStyle(StudioButtonStyle(restingFill: selected ? StudioColor.accent.opacity(0.17) : .clear))
            .help("Jump to line \(item.line)")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .padding(.leading, 10 + CGFloat(min(7, row.depth)) * NavigatorMetrics.indent)
        .frame(height: NavigatorMetrics.row)
    }

    private func visibleOutline(matching query: String) -> [NavigatorOutlineRow] {
        let items = model.outline
        var ancestorLevels: [Int] = []
        var hiddenBelow: Int?
        var rows: [NavigatorOutlineRow] = []
        for (index, item) in items.enumerated() {
            while let level = ancestorLevels.last, level >= item.level { ancestorLevels.removeLast() }
            let depth = ancestorLevels.count
            ancestorLevels.append(item.level)
            let hasChildren = index + 1 < items.count && items[index + 1].level > item.level
            if query.isEmpty {
                if let hiddenBelow, item.level > hiddenBelow { continue }
                hiddenBelow = hasChildren && collapsedHeadings.contains(item.id) ? item.level : nil
            } else if !item.title.localizedStandardContains(query) {
                continue
            }
            rows.append(NavigatorOutlineRow(item: item, depth: depth, hasChildren: hasChildren))
        }
        return rows
    }

    private var subfiles: some View {
        let paths = model.files.filter { $0.isTypst && $0 != model.entry && matchesFileFilter($0) }
        return Group {
            if paths.isEmpty {
                emptyNote(model.fileFilter.isEmpty ? "No subfiles" : "No matching subfiles")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(paths, id: \.self) { path in fileButton(path, title: path.relativePath) }
                    }
                    .padding(.horizontal, 7)
                }
            }
        }
    }

    private var fileNavigator: some View {
        VStack(spacing: 0) {
            rule
            HStack(spacing: 3) {
                Text("Project Files").font(.system(size: 13, weight: .medium)).foregroundStyle(StudioColor.muted)
                Spacer(minLength: 0)
                iconButton("arrow.clockwise", title: "Refresh Project Files") { model.refreshProject() }
                    .disabled(model.root == nil)
                iconButton("plus", title: model.root == nil ? "Save Document to Disk" : "Add a Typst File") { model.addProjectFile() }
            }
            .padding(.horizontal, NavigatorMetrics.inset).frame(height: 38)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    folderButton(model.projectName, id: "", depth: 0)
                        .help(model.root?.path ?? "Local draft — save to create a project on disk")
                    if !collapsedFolders.contains("") || !model.fileFilter.isEmpty {
                        ForEach(fileRows) { row in
                            if let path = row.node.path {
                                fileButton(path, title: path.name).padding(.leading, CGFloat(min(7, row.depth)) * NavigatorMetrics.indent + 15)
                            } else {
                                folderButton(row.node.name, id: row.node.id, depth: row.depth)
                                    .help(row.node.id)
                            }
                        }
                    }
                    if tree.isEmpty && !model.fileFilter.isEmpty {
                        Text("No matching files").font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.muted)
                            .padding(.leading, 14).frame(height: NavigatorMetrics.row)
                    }
                }
                .padding(.horizontal, 6)
            }
        }
    }

    private func fileButton(_ path: ProjectPath, title: String) -> some View {
        let selected = model.activeTabPath == path
        return Button { model.navigate(to: path) } label: {
            HStack(spacing: 4) {
                rowIcon(fileIcon(path))
                Text(title).font(.system(size: NavigatorMetrics.font)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                if model.entry == path {
                    Text("Entry").font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.muted)
                }
            }
            .padding(.horizontal, 5).frame(height: NavigatorMetrics.row)
        }
        .buttonStyle(StudioButtonStyle(restingFill: selected ? StudioColor.accent.opacity(0.20) : .clear))
        .help(path.relativePath)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if path.isTypst && path != model.entry { Button("Set as Typesetting Entry") { model.useAsEntry(path) } }
            if model.root != nil { Button("Reveal in Finder") { model.revealInFinder(path) } }
        }
    }

    private func folderButton(_ title: String, id: String, depth: Int) -> some View {
        let closed = collapsedFolders.contains(id) && model.fileFilter.isEmpty
        return Button { toggleFolder(id) } label: {
            HStack(spacing: 4) {
                chevron(closed: closed)
                rowIcon(id.isEmpty ? "folder.fill" : "folder")
                Text(title).font(.system(size: NavigatorMetrics.font, weight: id.isEmpty ? .medium : .regular)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5).frame(height: NavigatorMetrics.row)
        }
        .buttonStyle(StudioButtonStyle())
        .padding(.leading, CGFloat(min(7, depth)) * NavigatorMetrics.indent)
        .accessibilityValue(closed ? "Collapsed" : "Expanded")
    }

    private var searchNavigator: some View {
        VStack(spacing: 0) {
            rule
            sectionTitle("Find in Source")
            HStack(spacing: 4) {
                input("Find text", symbol: "magnifyingglass", text: $model.searchQuery).focused($searchFocused)
                Button { model.searchCaseSensitive.toggle() } label: {
                    Text("Aa").font(.system(size: NavigatorMetrics.detail, weight: .medium))
                        .foregroundStyle(model.searchCaseSensitive ? Color.white : StudioColor.secondary)
                        .frame(width: NavigatorMetrics.control, height: NavigatorMetrics.control)
                }
                .buttonStyle(StudioButtonStyle(restingFill: model.searchCaseSensitive ? StudioColor.accent : .clear))
                .help("Match case")
                .accessibilityLabel("Match case")
                .accessibilityAddTraits(model.searchCaseSensitive ? .isSelected : [])
            }
            .padding(.horizontal, 8)
            HStack(spacing: 4) {
                paneTab("This file", selected: !model.searchEntireProject) { model.searchEntireProject = false }
                paneTab("Project", selected: model.searchEntireProject) { model.searchEntireProject = true }
            }
            .padding(.horizontal, NavigatorMetrics.inset).padding(.vertical, 5)
            if !model.searchEntireProject {
                HStack(spacing: 4) {
                    input("Replace with", symbol: "arrow.left.arrow.right", text: $model.replacement)
                    Button { model.replaceAllInCurrentFile() } label: {
                        Text("Replace All").font(.system(size: NavigatorMetrics.detail, weight: .medium)).fixedSize()
                            .padding(.horizontal, 7).frame(height: NavigatorMetrics.control)
                    }
                    .buttonStyle(StudioButtonStyle(restingFill: Color.white.opacity(0.09)))
                    .disabled(model.searchQuery.isEmpty || model.searchGroups.isEmpty)
                    .help("Replace all matches in the active buffer")
                }
                .padding(.horizontal, 8).padding(.bottom, 5)
            }
            rule
            searchResults
        }
    }

    @ViewBuilder private var searchResults: some View {
        if model.searchQuery.isEmpty {
            emptyNote("Find text in Typst source, including unsaved edits.")
        } else if model.searching && model.searchGroups.isEmpty {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Searching")
        } else if model.searchGroups.isEmpty {
            emptyNote(model.searchTruncated ? "No matches in the files searched." : "No matches")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    Text("\(model.searchGroups.reduce(0) { $0 + $1.hits.count }) matches\(model.searchTruncated ? " (limited)" : "")")
                        .font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.muted)
                        .padding(.horizontal, 5).frame(height: NavigatorMetrics.row)
                    ForEach(model.searchGroups) { group in
                        Label(group.path.relativePath, systemImage: "doc.text")
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(StudioColor.secondary)
                            .lineLimit(1).truncationMode(.middle).padding(.horizontal, 5).frame(height: NavigatorMetrics.row)
                        ForEach(group.hits) { hit in
                            Button {
                                model.navigate(to: group.path, target: EditorJump(line: hit.line, column: hit.column, length: hit.length))
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\(hit.line)").foregroundStyle(StudioColor.muted).frame(minWidth: 22, alignment: .trailing)
                                    Text(hit.preview).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .font(.system(size: NavigatorMetrics.detail, design: .monospaced))
                                .padding(.horizontal, 5).frame(height: NavigatorMetrics.row)
                            }
                            .buttonStyle(StudioButtonStyle())
                            .help("\(group.path.relativePath):\(hit.line):\(hit.column)")
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
        }
    }

    private var issueNavigator: some View {
        let message = model.diagnosticMessage.flatMap { matchesIssueFilter($0) ? $0 : nil }
        let issues = model.diagnostics.enumerated().filter { _, issue in
            matchesIssueFilter(([issue.path ?? "", issue.message] + issue.hints).joined(separator: " "))
        }
        return VStack(spacing: 0) {
            rule
            sectionTitle("Typeset Issues", count: model.issueCount)
            if message == nil && issues.isEmpty {
                emptyNote(model.issueCount == 0 ? "No issues" : "No matching issues")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if let message {
                            issueCard(symbol: "exclamationmark.circle.fill", title: "Engine", message: message, hints: [], tint: StudioColor.red)
                        }
                        ForEach(issues, id: \.offset) { _, issue in
                            Button { model.openDiagnostic(issue) } label: {
                                let location = [issue.path, issue.line.map(String.init)].compactMap { $0 }.joined(separator: ":")
                                issueCard(symbol: issue.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill",
                                          title: location.isEmpty ? issue.severity.rawValue.capitalized : location,
                                          message: issue.message, hints: issue.hints, tint: issue.severity == .error ? StudioColor.red : StudioColor.amber)
                            }
                            .buttonStyle(StudioButtonStyle())
                            .help(issue.path == nil ? issue.message : "Jump to source")
                        }
                    }
                    .padding(.horizontal, 6).padding(.bottom, 4)
                }
            }
        }
    }

    private func issueCard(symbol: String, title: String, message: String, hints: [String], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint).lineLimit(1).truncationMode(.middle)
            Text(message).font(.system(size: NavigatorMetrics.font)).foregroundStyle(StudioColor.text)
            if !hints.isEmpty {
                Text(hints.joined(separator: "\n")).font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            rule
            HStack(spacing: 3) {
                switch model.navigator {
                case .outline:
                    if showsSubfiles { filter("Filter subfiles", text: $model.fileFilter) }
                    else { filter("Filter outline", text: $outlineFilter) }
                case .files: filter("Filter files", text: $model.fileFilter)
                case .issues: filter("Filter issues", text: $issueFilter)
                case .search: Spacer(minLength: 0)
                }
                iconButton("gearshape", title: "Settings") { model.presentsSettings = true }
            }
            .padding(.horizontal, NavigatorMetrics.inset).frame(height: 40)
        }
    }

    private func filter(_ title: String, text: Binding<String>) -> some View {
        input("Filter", symbol: "line.3.horizontal.decrease", text: text, accessibilityLabel: title)
    }

    private func input(_ placeholder: String, symbol: String, text: Binding<String>, accessibilityLabel: String? = nil) -> some View {
        HStack(spacing: 3) {
            rowIcon(symbol)
            TextField(placeholder, text: text, prompt: Text(placeholder).foregroundStyle(StudioColor.muted))
                .textFieldStyle(.plain).font(.system(size: NavigatorMetrics.detail))
                .accessibilityLabel(accessibilityLabel ?? placeholder)
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(StudioColor.secondary)
                        .frame(width: 22, height: 24)
                }
                .buttonStyle(StudioButtonStyle())
                .accessibilityLabel("Clear \((accessibilityLabel ?? placeholder).lowercased())")
            }
        }
        .padding(.horizontal, 6).frame(height: NavigatorMetrics.control)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: StudioMetrics.buttonRadius))
    }

    private func paneTab(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(size: NavigatorMetrics.font, weight: .semibold))
                .foregroundStyle(selected ? Color.white : StudioColor.text)
                .lineLimit(1).padding(.horizontal, 6)
                .frame(maxWidth: .infinity).frame(height: NavigatorMetrics.control)
        }
        .buttonStyle(StudioButtonStyle(kind: selected ? .selected : .subtle))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconButton(_ symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .foregroundStyle(StudioColor.secondary).frame(width: NavigatorMetrics.control, height: NavigatorMetrics.control)
        }
        .buttonStyle(StudioButtonStyle())
        .help(title)
        .accessibilityLabel(title)
    }

    private func sectionTitle(_ title: String, count: Int? = nil) -> some View {
        HStack(spacing: 3) {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(StudioColor.muted)
            Spacer(minLength: 0)
            if let count { countText(count) }
        }
        .padding(.horizontal, NavigatorMetrics.inset).frame(height: 33)
    }

    private func emptyNote(_ message: String) -> some View {
        Text(message)
            .font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.muted)
            .multilineTextAlignment(.center).padding(.horizontal, 10).padding(.top, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var rule: some View {
        Rectangle().fill(StudioColor.hairline).frame(height: 0.5).accessibilityHidden(true)
    }

    private func countText(_ count: Int) -> some View {
        Text(count, format: .number).monospacedDigit().font(.system(size: NavigatorMetrics.detail)).foregroundStyle(StudioColor.muted)
    }

    private func chevron(closed: Bool) -> some View {
        Image(systemName: closed ? "chevron.right" : "chevron.down")
            .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(StudioColor.secondary)
            .frame(width: 13).accessibilityHidden(true)
    }

    private func rowIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: NavigatorMetrics.icon, weight: .medium))
            .foregroundStyle(StudioColor.secondary).frame(width: NavigatorMetrics.iconColumn).accessibilityHidden(true)
    }

    private func fileIcon(_ path: ProjectPath) -> String {
        if path.isTypst { return "doc.text" }
        return switch path.name.split(separator: ".").last?.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "svg": "photo"
        case "pdf": "doc.richtext"
        case "bib", "yml", "yaml", "json", "csv": "list.bullet.rectangle"
        default: "doc"
        }
    }

    private func toggleFolder(_ id: String) {
        if collapsedFolders.contains(id) { collapsedFolders.remove(id) }
        else { collapsedFolders.insert(id) }
    }

    private func matchesFileFilter(_ path: ProjectPath) -> Bool {
        model.fileFilter.isEmpty || path.relativePath.localizedStandardContains(model.fileFilter)
    }

    private func matchesIssueFilter(_ text: String) -> Bool {
        issueFilter.isEmpty || text.localizedStandardContains(issueFilter)
    }

    private struct FileList: Equatable {
        let session: UUID
        let paths: [ProjectPath]
        let filter: String
    }

    private func updateTree() async {
        let paths = model.files, filter = model.fileFilter
        let worker = Task.detached(priority: .userInitiated) {
            FileNode.tree(filter.isEmpty ? paths : paths.filter { $0.relativePath.localizedStandardContains(filter) })
        }
        let nodes = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled else { return }
        tree = nodes
        updateRows()
    }

    private func updateRows() {
        let collapsed = model.fileFilter.isEmpty ? collapsedFolders : []
        var rows: [FileRow] = []
        func append(_ nodes: [FileNode], depth: Int) {
            for node in nodes {
                rows.append(FileRow(node: node, depth: depth))
                if !node.children.isEmpty && !collapsed.contains(node.id) { append(node.children, depth: depth + 1) }
            }
        }
        append(tree, depth: 1)
        fileRows = rows
    }
}

private struct NavigatorOutlineRow: Identifiable {
    let item: OutlineItem
    let depth: Int
    let hasChildren: Bool
    var id: Int { item.id }
}

private struct FileRow: Identifiable {
    let node: FileNode
    let depth: Int
    var id: String { node.id }
}

private struct FileNode: Sendable {
    let id: String
    let name: String
    let path: ProjectPath?
    let children: [FileNode]

    // Index siblings while constructing the tree. A wide project folder
    // shouldn't perform a linear search for every inserted file.
    private final class Branch {
        var path: ProjectPath?
        var children: [String: Branch] = [:]

        func ordered(prefix: String) -> [FileNode] {
            children.map { name, child in
                let id = prefix + name
                return FileNode(id: id, name: name, path: child.path, children: child.ordered(prefix: id + "/"))
            }.sorted { a, b in
                if (a.path == nil) != (b.path == nil) { return a.path == nil }
                let order = a.name.localizedStandardCompare(b.name)
                return order == .orderedSame ? a.id < b.id : order == .orderedAscending
            }
        }
    }

    static func tree(_ paths: [ProjectPath]) -> [FileNode] {
        let root = Branch()
        for path in paths {
            guard !Task.isCancelled else { return [] }
            var node = root
            for part in path.relativePath.split(separator: "/") {
                let name = String(part)
                if let child = node.children[name] { node = child }
                else {
                    let child = Branch()
                    node.children[name] = child
                    node = child
                }
            }
            node.path = path
        }
        return root.ordered(prefix: "")
    }
}
