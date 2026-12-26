import QuillframeEditor
import SwiftUI

struct StudioSettingsView: View {
    private enum Pane: Hashable { case general, input }

    let model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences
    @StudioState private var pane = Pane.general

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Settings").font(.system(size: 15, weight: .semibold))
                Spacer()
                Picker("Settings section", selection: $pane) {
                    Text("General").tag(Pane.general)
                    Text("Input").tag(Pane.input)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 172)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            StudioDivider()
            ScrollView {
                Group {
                    switch pane {
                    case .general: generalSettings
                    case .input: inputSettings
                    }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
            .id(pane)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: 280)
            StudioDivider()
            HStack {
                Spacer()
                Button("Done") { model.presentsSettings = false }
                    .keyboardShortcut(.defaultAction)
            }.padding(10)
        }
        .frame(width: 396)
        .background(.regularMaterial)
        .foregroundStyle(StudioColor.text)
        .tint(StudioColor.accent)
        .onExitCommand { model.presentsSettings = false }
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Editor").font(.system(size: 11, weight: .semibold)).foregroundStyle(StudioColor.secondary)
            HStack(spacing: 9) {
                Text("Font size")
                Spacer()
                Slider(value: $preferences.settings.fontSize, in: 9...24, step: 1)
                    .frame(width: 120).accessibilityLabel("Editor font size")
                Text("\(Int(preferences.settings.fontSize)) pt").monospacedDigit().frame(width: 34, alignment: .trailing)
            }
            option("Wrap long lines", value: $preferences.settings.wrapsLines)
            StudioDivider()
            option("Auto Save", value: $preferences.settings.autoSaveEnabled)
            Stepper(value: $preferences.settings.autoSaveIntervalMinutes, in: StudioSettings.autoSaveRange) {
                let minutes = preferences.settings.autoSaveIntervalMinutes
                Text(minutes == 1 ? "Every minute" : "Every \(minutes) minutes").monospacedDigit()
            }
            .controlSize(.small)
            .disabled(!preferences.settings.autoSaveEnabled)
            hint("Saves edits in all open files. Untitled drafts get a recovery copy in the Start Center.")
            StudioDivider()
            HStack {
                Text("Typesetting").font(.system(size: 11, weight: .semibold)).foregroundStyle(StudioColor.secondary)
                Spacer()
                Text(model.engineVersion.map { "Typst \($0) • Embedded" } ?? "Typst • Embedded")
                    .font(.system(size: 10)).foregroundStyle(StudioColor.muted)
            }
            option("Live typesetting", value: $preferences.settings.liveTypesetting)
            option("Allow Typst Universe downloads", value: $preferences.settings.allowPackageDownloads)
        }
    }

    private var inputSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Cursor indicator").accessibilityHidden(true)
                    Spacer()
                    Picker("Cursor indicator", selection: $preferences.settings.input.indicator) {
                        Text("Automatic").tag(EditorInputSettings.Indicator.automatic)
                        Text("Always").tag(EditorInputSettings.Indicator.always)
                        Text("Off").tag(EditorInputSettings.Indicator.off)
                    }
                    .labelsHidden().pickerStyle(.menu).controlSize(.small).frame(width: 116)
                }
                hint("中 Chinese   ·   A English   ·   ƒ Math\nShows briefly when you resume typing or switch modes.")
            }
            StudioDivider()
            option("Smart math delimiters", value: $preferences.settings.input.smartDelimiters,
                   detail: "Shift+4 inserts a pair of $ signs or exits at the closing $.\nOption+Shift+4 types ¥.")
            option("Smart math punctuation", value: $preferences.settings.input.smartPunctuation,
                   detail: "Convert common Chinese punctuation to ASCII in formulas only.")
            StudioDivider()
            option("Switch to English in math and Typst code", value: $preferences.settings.input.switchSources,
                   detail: "Only for supported macOS Chinese input sources. Switches back when you leave unless you change sources manually.")
        }
    }

    private func option(_ title: String, value: Binding<Bool>, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).accessibilityHidden(true)
                Spacer()
                Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if let detail { hint(detail) }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(StudioColor.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
