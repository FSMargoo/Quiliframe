import SwiftUI

struct StudioSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preferences: StudioPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings").font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 18).padding(.vertical, 13)
            StudioDivider()
            VStack(alignment: .leading, spacing: 11) {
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
                Text("Typesetting").font(.system(size: 11, weight: .semibold)).foregroundStyle(StudioColor.secondary)
                option("Live typesetting", value: $preferences.settings.liveTypesetting)
                option("Allow Typst Universe downloads", value: $preferences.settings.allowPackageDownloads)
                Text(model.engineVersion.map { "Typst \($0) • Embedded" } ?? "Typst • Embedded")
                    .font(.system(size: 10)).foregroundStyle(StudioColor.muted)
            }
            .font(.system(size: 12)).padding(18)
            StudioDivider()
            HStack {
                Spacer()
                Button("Done") { model.presentsSettings = false }
                    .keyboardShortcut(.defaultAction)
            }.padding(11)
        }
        .frame(width: 396)
        .background(.regularMaterial)
        .foregroundStyle(StudioColor.text)
        .tint(StudioColor.accent)
    }

    private func option(_ title: String, value: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}
