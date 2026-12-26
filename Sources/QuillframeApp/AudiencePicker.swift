import SwiftUI

struct AudiencePicker: View {
    let screens: [SlideDisplay]
    let preferred: CGDirectDisplayID?
    @StudioState var selected: SlideDisplay
    let finish: (SlideDisplay?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Audience Display").font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 18).padding(.vertical, 13)
            StudioDivider()
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(screens) { screen in
                        Button { selected = screen } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "display").font(.system(size: 18)).frame(width: 25)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name(screen)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    Text("\(Int(screen.frame.width)) × \(Int(screen.frame.height))\(screen.id == preferred ? "  ·  Editor" : "")")
                                        .font(.system(size: 11)).opacity(0.78)
                                }
                                Spacer()
                                if selected == screen { Image(systemName: "checkmark").font(.system(size: 13, weight: .medium)) }
                            }
                            .foregroundStyle(selected == screen ? Color.white : StudioColor.text)
                            .frame(height: 44).padding(.horizontal, 10)
                        }
                        .buttonStyle(StudioButtonStyle(kind: selected == screen ? .selected : .subtle))
                        .accessibilityAddTraits(selected == screen ? .isSelected : [])
                    }
                }.padding(.horizontal, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(screens.count, 4)) * 46).padding(.vertical, 10)
            Group {
                if let other = selected.presenter(in: screens, preferred: preferred) {
                    Label("Controls and private notes: \(name(other))", systemImage: "lock")
                } else {
                    Label("Controls and opened notes appear on the slides.", systemImage: "display")
                }
            }
            .font(.system(size: 11)).foregroundStyle(StudioColor.secondary)
            .padding(.horizontal, 18).padding(.bottom, 13)
            StudioDivider()
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Play") { finish(selected) }.keyboardShortcut(.defaultAction)
            }.padding(11)
        }
        .frame(width: 410).background(.regularMaterial)
        .foregroundStyle(StudioColor.text).tint(StudioColor.accent).preferredColorScheme(.dark)
        .ignoresSafeArea()
    }

    private func name(_ display: SlideDisplay) -> String {
        "\((screens.firstIndex(of: display) ?? 0) + 1). \(display.name)"
    }
}
