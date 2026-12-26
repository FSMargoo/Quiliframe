import AppKit
import Combine
import Foundation
import os
import QuartzCore
import SwiftUI

@main
struct QuillframeLauncher {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--verify-engine") {
            Task.detached { await EngineVerification.run() }
            dispatchMain()
        }

        if CommandLine.arguments.contains("--verify-workbench") {
            _ = NSApplication.shared
            Task { await WorkbenchVerification.run() }
            RunLoop.main.run()
            return
        }

        let started = ProcessInfo.processInfo.systemUptime
        if CommandLine.arguments.contains("--measure-workbench") {
            _ = NSApplication.shared
            Task { await WorkbenchVerification.measure(started: started) }
            RunLoop.main.run()
            return
        }
        let app = NSApplication.shared
        // A separately identified QA bundle can launch a disposable project without
        // loading or recording the installed application's documents or preferences.
        let validation = Bundle.main.bundleIdentifier?.hasPrefix("app.quillframe.validation.") == true
        let fixture = validation ? Bundle.main.object(forInfoDictionaryKey: "QuillframeFixturePath") as? String : nil
        let templateDirectory = validation
            ? Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Personal Templates", isDirectory: true)
            : TemplateCatalog.standardDirectory
        let delegate = StudioAppDelegate(started: started,
            preferences: validation ? StudioPreferences(defaults: nil) : nil,
            templateDirectory: templateDirectory,
            initialWorkspace: fixture.map { URL(fileURLWithPath: $0, isDirectory: true) },
            acceptsExternalDocuments: !validation)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class StudioAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let started: TimeInterval
    private let logger = Logger(subsystem: "app.quillframe.studio", category: "launch")
    private let preferences: StudioPreferences
    let model: WorkspaceModel
    private var welcomeWindow: NSWindow?
    private var editorWindow: NSWindow?
    private var window: NSWindow? { model.window }
    private var observers: Set<AnyCancellable> = []
    private var pendingFile: URL?
    private let acceptsExternalDocuments: Bool
    private var closing = false
    private var replyingToTermination = false

    init(started: TimeInterval, preferences: StudioPreferences? = nil, templateDirectory: URL? = nil,
         initialWorkspace: URL? = nil, acceptsExternalDocuments: Bool = true) {
        self.started = started
        self.pendingFile = initialWorkspace
        self.acceptsExternalDocuments = acceptsExternalDocuments
        let preferences = preferences ?? StudioPreferences()
        self.preferences = preferences
        if !preferences.remembersSystemRecents, let templateDirectory {
            // QA bundles and the offscreen workbench keep recovery data next to their disposable templates.
            let recovery = templateDirectory.deletingLastPathComponent().appendingPathComponent("Recovery", isDirectory: true)
            self.model = WorkspaceModel(preferences: preferences, templateDirectory: templateDirectory,
                                        recoveryStore: DraftRecoveryStore(directory: recovery))
        } else {
            self.model = WorkspaceModel(preferences: preferences, templateDirectory: templateDirectory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        prepareLaunch()
        model.onWindowChange = { [weak self] in
            // The session publishes its active tab after choosing the window.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.switchWindow(welcome: self.model.presentsWelcome)
            }
        }
        preferences.$settings.removeDuplicates()
            .scan((preferences.settings, preferences.settings)) { ($0.1, $1) }
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] pair in self?.model.applySettings(pair.1, from: pair.0) }
            .store(in: &observers)
        if let pendingFile {
            self.pendingFile = nil
            openAtLaunch(pendingFile)
        } else {
            switchWindow(welcome: true)
        }
    }

    // Finder already supplied the destination. Skip the start window, its
    // template library and its recent-file probes on the normal fast path.
    private func openAtLaunch(_ url: URL) {
        model.openWorkspace(url) { [weak self] in self?.showStartIfNeeded() }
        // Slow volumes should still get a window with an opening indicator.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.showStartIfNeeded()
        }
    }

    private func showStartIfNeeded() {
        if window == nil && model.presentsWelcome { switchWindow(welcome: true) }
    }

    private func reportFirstDisplay() {
        window?.displayIfNeeded()
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        logger.notice("First window prepared in \(ms, privacy: .public) ms (Swift entry point to first AppKit display pass)")
        if ProcessInfo.processInfo.environment["QUILLFRAME_REPORT_LAUNCH"] == "1" {
            FileHandle.standardError.write(Data("Quillframe: first AppKit display pass \(ms) ms\n".utf8))
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard acceptsExternalDocuments, let url = urls.last else { return }
        model.presentation.end()
        if let window {
            window.makeKeyAndOrderFront(nil)
            model.openWorkspace(url)
        } else if model.onWindowChange != nil {
            openAtLaunch(url)
        } else {
            pendingFile = url
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { switchWindow(welcome: model.presentsWelcome) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closing { return true }
        if sender === welcomeWindow {
            if model.hasDocuments { model.presentsWelcome = false }
            return true
        }
        model.presentation.end()
        guard model.needsClosePermission else { finishEditorClose(sender); return true }
        model.withClosePermission { [weak self, weak sender] in
            guard let self else { return }
            closing = true
            finishEditorClose(sender)
            sender?.close()
            closing = false
        }
        return false
    }

    private func finishEditorClose(_ editor: NSWindow?) {
        // Only after save/discard succeeds. Hide the outgoing window before
        // publishing the empty workspace; the welcome window is ordered on
        // the next run-loop turn and should never reveal that intermediate UI.
        editor?.orderOut(nil)
        model.closeProject()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if replyingToTermination { return .terminateLater }
        model.presentation.end()
        guard model.needsClosePermission else { return .terminateNow }
        replyingToTermination = true
        bringUpWindow()
        model.withClosePermission({ [weak self] in
            self?.replyingToTermination = false
            sender.reply(toApplicationShouldTerminate: true)
        }, canceled: { [weak self] in
            self?.replyingToTermination = false
            sender.reply(toApplicationShouldTerminate: false)
        })
        return .terminateLater
    }

    private func switchWindow(welcome: Bool) {
        let next: NSWindow
        let hidden: NSWindow?
        if welcome {
            if welcomeWindow == nil { welcomeWindow = makeWindow(welcome: true) }
            guard let welcomeWindow else { return }
            next = welcomeWindow
            hidden = editorWindow
        } else {
            guard model.hasDocuments else { return }
            if editorWindow == nil { editorWindow = makeWindow(welcome: false) }
            guard let editorWindow else { return }
            next = editorWindow
            hidden = welcomeWindow
        }
        guard window !== next || !next.isVisible else { return }
        let animate = hidden?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        next.alphaValue = animate ? 0.88 : 1
        hidden?.orderOut(nil)
        let firstWindow = window == nil
        model.window = next
        if welcome {
            next.title = "Quillframe"
            next.representedURL = nil
            next.isDocumentEdited = false
        } else if let document = model.activeDocument {
            next.title = "\(document.name) — Quillframe"
            next.representedURL = model.root.map { document.path.url(in: $0) }
            next.isDocumentEdited = model.hasUnsavedChanges
        }
        next.makeKeyAndOrderFront(nil)
        alignTrafficLights(in: next)
        // AppKit can lay out its titlebar a second time after ordering a window.
        DispatchQueue.main.async { [weak self, weak next] in
            if let next { self?.alignTrafficLights(in: next) }
        }
        if !welcome { model.focusEditor() }
        if firstWindow { reportFirstDisplay() }
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.075
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                next.animator().alphaValue = 1
            }
        }
    }

    func windowDidResize(_ notification: Notification) {
        if let window = notification.object as? NSWindow { alignTrafficLights(in: window) }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let window = notification.object as? NSWindow { alignTrafficLights(in: window) }
    }

    func alignTrafficLights(in window: NSWindow) {
        guard window.identifier?.rawValue == "quillframe.main", !window.styleMask.contains(.fullScreen),
              let content = window.contentView else { return }
        // Keep AppKit's genuine close/minimize/zoom buttons, hit targets and tracking.
        let top = content.isFlipped ? content.bounds.minY : content.bounds.maxY
        let direction: CGFloat = content.isFlipped ? 1 : -1
        let center = content.convert(NSPoint(x: 0, y: top + direction * StudioMetrics.titlebarHeight / 2), to: nil)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind), let chrome = button.superview else { continue }
            let target = chrome.convert(center, from: nil).y - button.frame.height / 2
            if abs(button.frame.minY - target) > 0.1 {
                button.setFrameOrigin(NSPoint(x: button.frame.minX, y: target))
            }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow { alignTrafficLights(in: window) }
    }

    func makeWindow(welcome: Bool) -> NSWindow {
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1220, height: 768)
        let preferred = welcome ? NSSize(width: 780, height: 480) : NSSize(width: 1140, height: 650)
        let minimum = welcome ? NSSize(width: 680, height: 410) : NSSize(width: 790, height: 450)
        let frame = NSRect(x: 0, y: 0, width: max(minimum.width, min(preferred.width, screen.width - 32)),
                           height: max(minimum.height, min(preferred.height, screen.height - 24)))
        var style: NSWindow.StyleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        if !welcome { style.insert(.miniaturizable) }
        let window = NSWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        window.title = welcome ? "Quillframe" : "Typst Editor"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentMinSize = minimum
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = welcome
        window.tabbingMode = .disallowed
        window.identifier = NSUserInterfaceItemIdentifier(welcome ? "quillframe.welcome" : "quillframe.main")
        if welcome {
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
        } else {
            window.collectionBehavior.insert(.fullScreenPrimary)
        }
        window.delegate = self

        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        let backdrop = StudioBackdrop(frame: content.bounds, welcome: welcome)
        content.addSubview(backdrop)
        // Window geometry is fixed by AppKit (min size + autoresizing), so
        // don't ask both SwiftUI panes for three additional fitting layouts.
        func hostView<Root: View>(_ root: Root) -> NSView {
            let view = NSHostingView(rootView: root)
            view.sizingOptions = []
            return view
        }
        let host = welcome
            ? hostView(StudioWelcomeRoot(model: model, preferences: preferences))
            : hostView(StudioRootView(model: model, preferences: preferences))
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        window.contentView = content
        window.center()
        return window
    }

    private func bringUpWindow() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        if window?.isVisible != true { switchWindow(welcome: model.presentsWelcome) }
    }

    @objc private func performMenuAction(_ item: NSMenuItem) {
        guard let id = item.identifier?.rawValue, let action = MenuAction(rawValue: id) else { return }
        if model.presentation.isPlaying {
            if action == .closeTab || action == .play { model.presentation.end() }
            return
        }
        bringUpWindow()
        switch action {
        case .play, .playHere: model.playSlides(fromCurrentPage: action == .playHere)
        case .startCenter: model.presentsWelcome = true; window?.makeFirstResponder(nil)
        case .newDocument: model.openTemplate()
        case .open: model.openPanel()
        case .openProject: model.openPanel(projectOnly: true)
        case .sample: model.openTemplate(.studio)
        case .newFile: model.addProjectFile()
        case .save: model.saveActive()
        case .saveCopy: model.saveActiveAsCopy()
        case .saveAll: model.saveAll { [weak self] complete in if complete { self?.model.announce("Changes saved") } }
        case .reload: model.reloadActive()
        case .refresh: model.refreshProject()
        case .export: model.exportPDF()
        case .closeTab: if let id = model.activeDocumentID { model.closeTab(id) }
        case .find: model.showFind(project: false)
        case .findProject: model.showFind(project: true)
        case .settings: model.presentsSettings = true
        case .sidebar: model.sidebarVisible.toggle()
        case .editor: model.setLayout(.editor)
        case .split: model.setLayout(.split)
        case .preview: model.setLayout(.preview)
        case .files: switchNavigator(.files)
        case .outline: switchNavigator(.outline)
        case .issues: switchNavigator(.issues)
        case .typeset: model.requestCompile()
        case .live: preferences.settings.liveTypesetting.toggle()
        case .sync: model.synchronizeToPreview()
        case .zoomIn: model.preview.request(.zoomIn)
        case .zoomOut: model.preview.request(.zoomOut)
        case .zoomFit: model.preview.request(.fit)
        case .documentation:
            if let url = URL(string: "https://typst.app/docs/") { NSWorkspace.shared.open(url) }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let id = item.identifier?.rawValue, let action = MenuAction(rawValue: id) else { return true }
        if action == .play { item.title = model.presentation.isPlaying ? "End Slideshow" : "Play Slideshow" }
        if model.presentation.isPlaying { return action == .play }
        switch action {
        case .play: return model.canPresent
        case .playHere: return model.canPresent && model.preview.displayedTicket == model.pdf?.id && model.layout != .editor
        case .newFile, .reload, .refresh: return model.root != nil
        case .export, .sync: return model.canExport
        case .zoomIn, .zoomOut, .zoomFit: return model.pdf != nil
        case .live:
            item.state = preferences.settings.liveTypesetting ? .on : .off
            return model.hasDocuments
        case .sidebar:
            item.state = model.sidebarVisible ? .on : .off
            return model.hasDocuments && !model.presentsWelcome
        case .editor, .split, .preview:
            let corresponding: WorkspaceLayout = action == .editor ? .editor : action == .split ? .split : .preview
            item.state = model.layout == corresponding ? .on : .off
            return model.hasDocuments && !model.presentsWelcome
        case .save, .saveCopy, .saveAll, .closeTab, .find, .findProject, .files, .outline, .issues, .typeset:
            return model.hasDocuments
        default: return true
        }
    }

    private func switchNavigator(_ mode: NavigatorMode) {
        model.presentsWelcome = false
        model.sidebarVisible = true
        model.navigator = mode
    }

    private enum MenuAction: String {
        case startCenter, newDocument, open, openProject, sample, newFile, save, saveCopy, saveAll, reload, refresh, export, closeTab
        case find, findProject, settings, sidebar, editor, split, preview, files, outline, issues, typeset, live, sync
        case zoomIn, zoomOut, zoomFit, play, playHere, documentation
    }

    func prepareLaunch() {
        // No request, document I/O, or wait on the main actor. A file opened
        // immediately uses the same queue while AppKit builds the first view.
        model.compiler.prewarm()
        installMenu()
    }

    private func installMenu() {
        let main = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let submenu = NSMenu(title: title)
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            root.submenu = submenu
            main.addItem(root)
            return submenu
        }
        func item(_ title: String, _ action: MenuAction, _ key: String = "", modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: key)
            item.target = self
            item.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func standard(_ title: String, _ selector: String, _ key: String = "", modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: NSSelectorFromString(selector), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func put(_ menu: NSMenu, _ items: NSMenuItem...) { items.forEach(menu.addItem(_:)) }
        let shiftCommand: NSEvent.ModifierFlags = [.command, .shift]
        let optionCommand: NSEvent.ModifierFlags = [.command, .option]

        let app = menu("Quillframe")
        put(app, standard("About Quillframe", "orderFrontStandardAboutPanel:"), .separator(),
            item("Settings…", .settings, ","), .separator(), standard("Hide Quillframe", "hide:", "h"),
            standard("Hide Others", "hideOtherApplications:", "h", modifiers: optionCommand), standard("Show All", "unhideAllApplications:"),
            .separator(), standard("Quit Quillframe", "terminate:", "q"))
        let file = menu("File")
        put(file, item("New Typst Document", .newDocument, "n"), item("New File in Project…", .newFile, "n", modifiers: shiftCommand),
            item("Open File or Project…", .open, "o"), item("Open Project Folder…", .openProject, "o", modifiers: shiftCommand),
            item("Start Center", .startCenter, "o", modifiers: optionCommand), item("Open Studio Sample", .sample), .separator(),
            item("Close Tab", .closeTab, "w"), standard("Close Window", "performClose:", "w", modifiers: shiftCommand), .separator(),
            item("Save", .save, "s"), item("Save All", .saveAll, "s", modifiers: optionCommand),
            item("Save As Copy…", .saveCopy, "s", modifiers: shiftCommand), item("Reload File from Disk", .reload),
            item("Refresh Project", .refresh), .separator(), item("Export PDF…", .export, "e"))
        let edit = menu("Edit")
        put(edit, standard("Undo", "undo:", "z"), standard("Redo", "redo:", "z", modifiers: shiftCommand), .separator(),
            standard("Cut", "cut:", "x"), standard("Copy", "copy:", "c"), standard("Paste", "paste:", "v"),
            standard("Select All", "selectAll:", "a"), .separator(), item("Find in File", .find, "f"),
            item("Find in Project", .findProject, "f", modifiers: shiftCommand))
        let view = menu("View")
        put(view, item("Toggle Navigator", .sidebar, "0"), item("Editor Only", .editor, "1"),
            item("Split View", .split, "2"), item("Preview Only", .preview, "3"), .separator(),
            item("Files", .files), item("Outline", .outline), item("Typeset Issues", .issues), .separator(),
            item("Zoom In", .zoomIn, "+"), item("Zoom Out", .zoomOut, "-"),
            item("Fit PDF to Width", .zoomFit, "=", modifiers: shiftCommand), .separator(),
            item("Play Slideshow", .play, "\r", modifiers: shiftCommand), item("Play from This Page", .playHere),
            standard("Toggle Full Screen", "toggleFullScreen:", "f", modifiers: [.command, .control]))
        let typeset = menu("Typeset")
        put(typeset, item("Typeset Now", .typeset, "\r"), item("Live Typesetting", .live), .separator(),
            item("Reveal Source in Preview", .sync, "j", modifiers: shiftCommand))
        let window = menu("Window")
        put(window, standard("Minimize", "performMiniaturize:", "m"), standard("Zoom Window", "performZoom:"),
            .separator(), standard("Bring All to Front", "arrangeInFront:"))
        NSApp.windowsMenu = window
        let help = menu("Help")
        put(help, item("Typst Documentation", .documentation), item("Open Studio Sample", .sample))
        NSApp.helpMenu = help
        NSApp.mainMenu = main
    }
}
