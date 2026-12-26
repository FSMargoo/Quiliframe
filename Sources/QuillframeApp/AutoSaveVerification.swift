import AppKit
import QuillframeEditor
import QuillframeWorkspace

@MainActor
extension WorkbenchVerification {
    private static func checkSettingsMigration() throws {
        let oldData = Data(#"{"liveTypesetting":false,"wrapsLines":false,"fontSize":17,"allowPackageDownloads":true}"#.utf8)
        var settings = try JSONDecoder().decode(StudioSettings.self, from: oldData)
        try require(settings.autoSaveEnabled && settings.autoSaveIntervalMinutes == 2 && !settings.liveTypesetting
                    && !settings.wrapsLines && settings.fontSize == 17 && settings.allowPackageDownloads,
                    "Automatic saving defaults to two minutes without resetting existing preferences")
        let input = settings.input
        try require(input.indicator == .automatic && input.smartDelimiters && input.smartPunctuation && !input.switchSources,
                    "Legacy preferences enable math typing without opting into input source switching")
        settings.autoSaveIntervalMinutes = 0
        settings.autoSaveEnabled = false
        settings.input.indicator = .off
        settings.input.smartDelimiters = false
        settings.input.smartPunctuation = false
        settings.input.switchSources = true
        let restored = try JSONDecoder().decode(StudioSettings.self, from: JSONEncoder().encode(settings))
        try require(restored.autoSaveIntervalMinutes == 1 && !restored.autoSaveEnabled, "Auto Save preferences persist and are bounded")
        try require(restored.input == settings.input, "Custom input preferences survive a round trip")

        let partial = Data(#"{"input":{"indicator":"future","smartDelimiters":false},"fontSize":19}"#.utf8)
        let migrated = try JSONDecoder().decode(StudioSettings.self, from: partial)
        var expected = EditorInputSettings()
        expected.smartDelimiters = false
        try require(migrated.input == expected && migrated.fontSize == 19,
                    "Unknown indicators and missing keys fall back without losing other input preferences")
        let unsupported = Data(#"{"input":"future","autoSaveEnabled":false,"allowPackageDownloads":true,"eraserRadius":26}"#.utf8)
        let preserved = try JSONDecoder().decode(StudioSettings.self, from: unsupported)
        try require(preserved.input == input && !preserved.autoSaveEnabled && preserved.allowPackageDownloads && preserved.eraserRadius == 26,
                    "An unsupported input format leaves unrelated settings intact")
        print("PASS Input preferences: legacy defaults, partial migration, unknown formats and custom values")
    }

    static func checkAutoSave(in window: NSWindow, directory: URL) async throws {
        try checkSettingsMigration()
        let folder = directory.appendingPathComponent("Timed Save", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("main.typ"), chapter = folder.appendingPathComponent("chap.typ")
        try Data("initial".utf8).write(to: url)
        try Data("before".utf8).write(to: chapter)
        let recovery = DraftRecoveryStore(directory: directory.appendingPathComponent("Drafts", isDirectory: true))
        let preferences = StudioPreferences(defaults: nil)
        preferences.settings.liveTypesetting = false
        let model = WorkspaceModel(preferences: preferences, templateDirectory: nil, recoveryStore: recovery,
                                   autoSaveMinute: .milliseconds(95))
        model.openWorkspace(url)
        try await wait("open timed save fixture", in: window) { model.activeDocument?.name == "main.typ" }
        guard let id = model.activeDocumentID else { throw Failure(reason: "Missing timed save document") }
        model.navigate(to: try ProjectPath("chap.typ"))
        try await wait("open second tab", in: window) { model.activeDocument?.name == "chap.typ" }
        guard let other = model.activeDocumentID else { throw Failure(reason: "Missing second tab") }
        model.edit("changed chapter", in: other)
        model.edit("timed edit", in: id)
        try await wait("timer published both tabs", in: window) { !model.hasUnsavedChanges && model.saveTasks.isEmpty }
        try require(try Data(contentsOf: url) == Data("timed edit".utf8) && Data(contentsOf: chapter) == Data("changed chapter".utf8),
                    "Autosave writes all dirty tabs, even with live typesetting disabled")

        func configure(_ enabled: Bool, minutes: Int) {
            let old = preferences.settings
            preferences.settings.autoSaveEnabled = enabled
            preferences.settings.autoSaveIntervalMinutes = minutes
            model.applySettings(preferences.settings, from: old)
        }
        configure(false, minutes: 1)
        model.edit("held back", in: id)
        try await Task.sleep(for: .milliseconds(280))
        try require(model.hasUnsavedChanges && (try Data(contentsOf: url)) == Data("timed edit".utf8), "Disable cancels pending timer")
        configure(true, minutes: 60)
        try await Task.sleep(for: .milliseconds(230))
        try require(model.hasUnsavedChanges, "New interval replaces the original cadence")
        configure(true, minutes: 1)
        try await wait("new one-minute interval", in: window) { !model.hasUnsavedChanges }
        configure(true, minutes: 60)

        model.edit("before a later edit", in: id)
        model.autoSaveNow()
        model.edit("after a later edit", in: id)
        try await wait("in-flight revision published", in: window) { model.saveTasks.isEmpty }
        try require(model.hasUnsavedChanges && model.text(for: id) == "after a later edit" &&
                    (try Data(contentsOf: url)) == Data("before a later edit".utf8), "Autosave changes only the saved baseline")
        model.autoSaveNow()
        model.edit("manual save wins", in: id)
        var manual: Bool?
        model.saveDocument(id) { manual = $0 }
        try await wait("manual save queued behind autosave", in: window) { manual != nil }
        try require(manual == true && !model.hasUnsavedChanges && (try Data(contentsOf: url)) == Data("manual save wins".utf8),
                    "Overlapping manual save uses the new revision")

        model.edit("in-flight text", in: id)
        model.autoSaveNow()
        model.edit("manual save wins", in: id) // Undo back to the previous on-disk revision.
        model.refreshProject()
        try await wait("refresh while undoing an autosave", in: window) { model.saveTasks.isEmpty && model.canExport }
        try require(model.hasUnsavedChanges && model.text(for: id) == "manual save wins" &&
                    (try Data(contentsOf: url)) == Data("in-flight text".utf8), "Refresh respects Undo during publication")

        model.edit("未保存的编辑", in: id)
        try Data("external edit".utf8).write(to: url, options: .atomic)
        model.autoSaveNow()
        try await wait("external edit detected without a sheet", in: window) { model.autoSaveIssue != nil && model.recoveryIO == nil }
        let conflicts = try await recovery.records()
        try require(model.hasUnsavedChanges && (try Data(contentsOf: url)) == Data("external edit".utf8)
                    && conflicts.first?.text == "未保存的编辑" && model.text(for: id) == "未保存的编辑",
                    "External change and local edit both survive conflict")
        model.closeProject()
        await model.recoveryIO?.value
        model.openTemplate(.blank)
        guard let draft = model.activeDocumentID else { throw Failure(reason: "Missing recovery fixture") }
        let content = "中文临时草稿\n演讲要点\n"
        model.edit(content, in: draft)
        model.autoSaveNow()
        await model.recoveryIO?.value
        let relaunched = WorkspaceModel(preferences: preferences, templateDirectory: nil, recoveryStore: recovery)
        try await wait("recovery records loaded", in: window) { !relaunched.recoveryRecords.isEmpty }
        guard let record = relaunched.recoveryRecords.first else { throw Failure(reason: "No recovery copy") }
        relaunched.recover(record)
        try require(relaunched.activeDocument?.text == content && relaunched.hasUnsavedChanges && relaunched.root == nil,
                    "Recovery opens a detached unsaved buffer")
        let output = folder.appendingPathComponent("Recovered.typ")
        try relaunched.saveDocument(record.id, to: output, keepEditing: true)
        await relaunched.recoveryIO?.value
        let remaining = try await recovery.records()
        try require(remaining.isEmpty && (try Data(contentsOf: output)) == Data(content.utf8), "Saving clears the recovery journal")
        model.closeProject()
        relaunched.closeProject()
        await model.recoveryIO?.value
        print("PASS Auto Save settings migration, live clock, cadence/off, multi-tab, concurrent edits and manual save, disk conflict and draft recovery")
    }
}
