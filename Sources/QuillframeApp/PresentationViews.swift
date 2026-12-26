import SwiftUI

/// The projected window gets only the current paper and its markup.
struct AudienceView: View {
    @ObservedObject var show: SlideShow

    var body: some View {
        SlideSurface(show: show).background(.black).ignoresSafeArea()
    }
}

struct SoloPlaybackView: View {
    @ObservedObject var show: SlideShow
    let notes: SpeakerNotes
    let end: () -> Void
    @StudioState private var overTools = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        AudienceView(show: show)
            .overlay(alignment: .topTrailing) {
                if show.showsNotes {
                    NotesPanel(show: show, notes: notes, canClose: true)
                        .frame(width: 320, height: 236)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        .studioOutline(9).shadow(color: .black.opacity(0.23), radius: 8, y: 3)
                        .padding(16)
                }
            }
            .overlay(alignment: .bottom) {
                if (show.showsTools || overTools || show.showsNotes || show.clearing != nil) && !show.isDrawing {
                    HStack(spacing: 7) {
                        PageButtons(show: show)
                        MarkupTools(show: show)
                        StudioToolbarGroup {
                            StudioIconButton(symbol: "note.text", title: "Show notes on this screen", selected: show.showsNotes,
                                             size: 29, glyphSize: 15) { show.showsNotes.toggle() }
                            rule
                            EndButton(end: end)
                        }
                    }
                    .padding(.horizontal, 6).frame(height: StudioMetrics.titlebarHeight)
                    .background(StudioColor.titlebar).background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .studioOutline(11).shadow(color: .black.opacity(0.23), radius: 7, y: 3)
                    .onHover { overTools = $0 }
                    .padding(.bottom, 14)
                    .transition(.opacity)
                }
            }
            .onContinuousHover { phase in
                guard case .active = phase, !show.isDrawing, show.tool == .navigate else { return }
                show.showToolsBriefly()
            }
            .overlay(alignment: .bottom) {
                if !show.showsTools && !show.isDrawing {
                    Color.clear.frame(height: 18).contentShape(Rectangle()).onHover { if $0 { show.showToolsBriefly() } }
                }
            }
            .onAppear { show.showToolsBriefly() }
            .animation(StudioMotion.selection(reduced: reduceMotion), value: show.showsTools)
            .foregroundStyle(StudioColor.text).preferredColorScheme(.dark)
    }
}

struct PresenterConsole: View {
    @ObservedObject var show: SlideShow
    let notes: SpeakerNotes
    let displayName: String
    let end: () -> Void
    @StudioState private var sideHidden = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            StudioDivider()
            GeometryReader { area in
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        PanelBar(symbol: "play.rectangle", title: "Current Slide") {
                            Text("Slide \(show.page) of \(show.count)").monospacedDigit()
                        }
                        SlideSurface(show: show).padding(14).background(StudioColor.preview)
                    }
                    if !sideHidden {
                        StudioDivider(vertical: true)
                        VStack(spacing: 0) {
                            PanelBar(symbol: "rectangle.on.rectangle", title: "Up Next") {
                                if show.page < show.count { Text("Slide \(show.page + 1)").monospacedDigit() }
                            }
                            Group {
                                if show.page < show.count {
                                    SlideSurface(show: show, upcoming: true).padding(10)
                                } else {
                                    StudioEmpty(symbol: "checkmark.circle", title: "End of slideshow", detail: "Press Esc to finish.")
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                            .frame(height: area.size.height * 0.38)
                            .background(StudioColor.preview)
                            StudioDivider()
                            NotesPanel(show: show, notes: notes, canClose: false)
                        }
                        .frame(width: min(max(260, area.size.width * 0.30), area.size.width * 0.44))
                        .transition(.move(edge: .trailing))
                    }
                }
                .clipped()
            }
            StudioDivider()
            footer
        }
        .foregroundStyle(StudioColor.text).tint(StudioColor.accent).preferredColorScheme(.dark)
        .background(StudioColor.frame)
    }

    private var toolbar: some View {
        HStack(spacing: 9) {
            PageButtons(show: show)
            MarkupTools(show: show)
            Spacer(minLength: 4)
            TimelineView(.periodic(from: show.started, by: 1)) { tick in
                let seconds = max(0, Int(tick.date.timeIntervalSince(show.started)))
                HStack(spacing: 5) {
                    Image(systemName: "stopwatch").font(.system(size: 13))
                    Text(String(format: "%02d:%02d", seconds / 60, seconds % 60)).monospacedDigit()
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(StudioColor.secondary)
                .help("Elapsed time")
            }
            StudioToolbarGroup {
                StudioIconButton(symbol: "sidebar.right", title: sideHidden ? "Show presenter sidebar" : "Hide presenter sidebar",
                                 selected: !sideHidden, size: 30, glyphSize: 17) {
                    withAnimation(StudioMotion.panes(reduced: reduceMotion)) { sideHidden.toggle() }
                }
                rule
                EndButton(end: end)
            }
        }
        .padding(.horizontal, 10).frame(height: StudioMetrics.titlebarHeight)
        .background(StudioColor.titlebar)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: "display").foregroundStyle(StudioColor.green)
            Text(displayName).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading)
            rule
            StudioIconButton(symbol: "chevron.left.2", title: "First slide", size: 20, glyphSize: 11) { show.go(to: 1) }
                .disabled(show.page == 1)
            Slider(value: Binding(get: { Double(show.page) }, set: { show.go(to: Int($0.rounded())) }),
                   in: 1...Double(max(2, show.count)))
                .controlSize(.small).disabled(show.count == 1).accessibilityLabel("Go to slide")
            StudioIconButton(symbol: "chevron.right.2", title: "Last slide", size: 20, glyphSize: 11) { show.go(to: show.count) }
                .disabled(show.page == show.count)
            rule
            Text("Esc to end")
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(StudioColor.secondary)
        .padding(.horizontal, 10).frame(height: StudioMetrics.panelBarHeight + 3).background(StudioColor.panelBar)
    }
}

private var rule: some View { StudioDivider(vertical: true).frame(height: 13).padding(.horizontal, 2) }

private struct PanelBar<Trailing: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(StudioColor.muted)
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(StudioColor.text)
                Spacer(minLength: 4)
                trailing()
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(StudioColor.secondary)
            .padding(.horizontal, 9).frame(height: StudioMetrics.panelBarHeight)
            .background(StudioColor.panelBar)
            StudioDivider()
        }
    }
}

private struct NotesPanel: View {
    @ObservedObject var show: SlideShow
    @ObservedObject var notes: SpeakerNotes
    let canClose: Bool
    @StudioState private var fontSize: CGFloat = 15

    var body: some View {
        let page = show.page
        VStack(spacing: 0) {
            PanelBar(symbol: canClose ? "note.text" : "lock", title: canClose ? "On-Screen Notes" : "Private Notes") {
                StudioIconButton(symbol: "textformat.size.smaller", title: "Smaller notes", size: 20, glyphSize: 12) { fontSize -= 1 }
                    .disabled(fontSize <= 11)
                StudioIconButton(symbol: "textformat.size.larger", title: "Larger notes", size: 20, glyphSize: 12) { fontSize += 1 }
                    .disabled(fontSize >= 28)
                if canClose {
                    rule
                    StudioIconButton(symbol: "xmark", title: "Hide notes", size: 20, glyphSize: 11) { show.showsNotes = false }
                }
            }
            TextEditor(text: Binding(get: { notes[page] }, set: { notes[page] = $0 }))
                .id(page).font(.system(size: fontSize)).scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if notes[page].isEmpty {
                        Text("Add notes for slide \(page)…").font(.system(size: fontSize)).foregroundStyle(StudioColor.muted)
                            .padding(.leading, 5).allowsHitTesting(false)
                    }
                }
                .padding(8).accessibilityLabel("Notes for slide \(page)")
            Text(notes.isPersistent ? "Saved on this Mac" : "In memory only")
                .font(.system(size: 10)).foregroundStyle(StudioColor.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 8)
        }
        .background(StudioColor.editor)
    }
}

private struct PageButtons: View {
    @ObservedObject var show: SlideShow

    var body: some View {
        StudioToolbarGroup {
            StudioIconButton(symbol: "chevron.left", title: "Previous slide (←)", size: 29, glyphSize: 13) { show.go(to: show.page - 1) }
                .disabled(show.page == 1)
            Text("\(show.page) / \(show.count)").font(.system(size: 12, weight: .medium)).monospacedDigit()
                .frame(minWidth: 42).fixedSize()
            StudioIconButton(symbol: "chevron.right", title: "Next slide (→)", size: 29, glyphSize: 13) { show.go(to: show.page + 1) }
                .disabled(show.page == show.count)
        }
    }
}

private struct MarkupTools: View {
    @ObservedObject var show: SlideShow

    var body: some View {
        StudioToolbarGroup {
            if let request = show.clearing {
                ClearSlideSlider(show: show, request: request).id(request)
            } else {
                ForEach(SlideShow.Tool.allCases.filter { $0 != .eraser }, id: \.self) { tool in
                    StudioIconButton(symbol: tool.symbol, title: tool.rawValue, selected: show.tool == tool,
                                     size: 29, glyphSize: 15) { show.tool = tool }
                        .accessibilityAddTraits(show.tool == tool ? .isSelected : [])
                }
                rule
                Group {
                    if show.tool == .eraser {
                        EraserRadius(show: show)
                    } else {
                        colors
                    }
                }.frame(width: 144)
                rule
                StudioIconButton(symbol: "arrow.uturn.backward", title: "Undo annotation (⌘Z)", size: 29, glyphSize: 13) {
                    show.undoStroke()
                }.disabled(!show.canUndo)
                EraserButton(show: show)
            }
        }
    }

    private var colors: some View {
        HStack(spacing: 5) {
            ForEach(SlideShow.Ink.allCases, id: \.self) { ink in
                Button {
                    show.ink = ink
                    if show.tool != .highlighter { show.tool = .pen }
                } label: {
                    Circle().fill(ink.color).frame(width: 11, height: 11)
                        .padding(3).overlay { Circle().strokeBorder(.white.opacity(show.ink == ink ? 0.85 : 0), lineWidth: 1) }
                        .frame(width: 29, height: 29)
                }
                .buttonStyle(StudioButtonStyle()).help(ink.rawValue).accessibilityLabel(ink.rawValue)
                .accessibilityAddTraits(show.ink == ink ? .isSelected : [])
            }
        }
    }
}

private struct EndButton: View {
    let end: () -> Void

    var body: some View {
        Button(action: end) {
            HStack(spacing: 5) {
                Image(systemName: "stop.fill").font(.system(size: 11))
                Text("End").font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 7).frame(height: 29)
        }.buttonStyle(StudioButtonStyle()).help("End slideshow (Esc)")
    }
}
