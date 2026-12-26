import AppKit
import SwiftUI

// Use the property wrapper on SDKs whose standalone toolchain ships without SwiftUI macros.
typealias StudioState<Value> = SwiftUI.State<Value>

enum StudioMetrics {
    static let titlebarHeight: CGFloat = 44
    static let panelBarHeight: CGFloat = 25
    static let sidebarWidth: CGFloat = 272
    static let sidebarMinimumWidth: CGFloat = 232
    static let buttonRadius: CGFloat = 6
}

enum StudioColor {
    static let frame = color(0x25272a)
    static let titlebar = color(0x1f2129).opacity(0.66)
    static let panelBar = color(0x232323)
    static let top = color(0x1c1e23)
    static let panel = color(0x242427)
    static let editor = color(0x2b2b2b)
    static let preview = color(0x262626)
    static let elevation = color(0x343539)
    static let hover = Color.white.opacity(0.088)
    static let line = Color.white.opacity(0.14)
    static let hairline = Color.white.opacity(0.13)
    static let text = color(0xe2e2e4)
    static let secondary = color(0xb6b6bb)
    static let muted = color(0x8d8e94)
    static let accent = color(0x087df0)
    static let green = color(0x39ca68)
    static let amber = color(0xf0bd73)
    static let red = color(0xff777c)

    static func color(_ rgb: UInt32) -> Color {
        Color(red: Double(rgb >> 16 & 255) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

extension View {
    func studioOutline(_ radius: CGFloat, color: Color = StudioColor.line) -> some View {
        overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(color, lineWidth: 0.5).allowsHitTesting(false)
        }
    }
}

// Only explicit interactions animate. Keep the leading response immediate and
// round off the end rather than pausing on both ends of each gesture.
enum StudioMotion {
    static func panes(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.20, 0.72, 0.24, 1, duration: 0.145)
    }

    static func selection(reduced: Bool) -> Animation? {
        reduced ? nil : .easeOut(duration: 0.085)
    }
}

struct StudioDivider: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(StudioColor.hairline)
            .frame(width: vertical ? 0.5 : nil, height: vertical ? nil : 0.5)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct StudioToolbarGroup<Content: View>: View {
    var spacing: CGFloat = 1
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: spacing, content: content)
            .padding(.horizontal, 3).frame(height: 34)
            .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            .studioOutline(9, color: Color.white.opacity(0.10))
    }
}

struct StudioButtonStyle: ButtonStyle {
    enum Kind { case subtle, surface, primary, selected }
    var kind: Kind = .subtle
    var radius: CGFloat = StudioMetrics.buttonRadius
    var restingFill: Color = .clear

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, kind: kind, radius: radius, restingFill: restingFill)
    }

    private struct Chrome: View {
        let configuration: Configuration
        let kind: Kind
        let radius: CGFloat
        let restingFill: Color
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @StudioState private var hovered = false

        var body: some View {
            configuration.label
                .background {
                    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                    if restingFill != .clear { shape.fill(restingFill) }
                    shape.fill(background)
                    if kind == .surface { shape.strokeBorder(StudioColor.line, lineWidth: 0.5) }
                }
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.40)
                .onHover { hovered = $0 }
                .animation(StudioMotion.selection(reduced: reduceMotion), value: hovered)
                .animation(StudioMotion.selection(reduced: reduceMotion), value: kind)
                .animation(reduceMotion || configuration.isPressed ? nil : .easeOut(duration: 0.075), value: configuration.isPressed)
        }

        private var background: Color {
            let pressed = enabled && configuration.isPressed
            let over = enabled && hovered
            return switch kind {
            case .subtle: Color.white.opacity(pressed ? 0.18 : over ? 0.11 : 0)
            case .surface: Color.white.opacity(pressed ? 0.24 : over ? 0.17 : 0.10)
            case .primary, .selected: pressed ? StudioColor.color(0x066ed5) : over ? StudioColor.color(0x2491ff) : StudioColor.accent
            }
        }
    }
}

struct StudioIconButton: View {
    let symbol: String
    let title: String
    var selected = false
    var size: CGFloat = 16
    var glyphSize: CGFloat? = nil
    var tint: Color? = nil
    // Adjust asymmetric symbols without moving their highlight or hit target.
    var opticalOffset: CGFloat = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: glyphSize ?? (size > 19 ? 12 : 9.5), weight: .medium))
                .foregroundStyle(tint ?? (selected ? Color.white : StudioColor.secondary))
                .offset(y: opticalOffset)
                .frame(width: size, height: size)
        }
        .buttonStyle(StudioButtonStyle(kind: selected ? .selected : .subtle))
        .help(title)
        .accessibilityLabel(title)
    }
}

/// The content below stays transparent so the compositor can sample the windows behind it.
final class StudioBackdrop: NSVisualEffectView {
    override var allowsVibrancy: Bool { true }

    init(frame: NSRect, welcome: Bool) {
        super.init(frame: frame)
        material = welcome ? .hudWindow : .sidebar
        blendingMode = .behindWindow
        state = .active
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { nil }
}

struct StudioEmpty: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(StudioColor.muted).accessibilityHidden(true)
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(StudioColor.text)
            Text(detail).font(.system(size: 10)).foregroundStyle(StudioColor.muted)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }
}
