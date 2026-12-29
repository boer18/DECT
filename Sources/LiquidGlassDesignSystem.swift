import AppKit
import SwiftUI

// MARK: - Native macOS Window Chrome Configurator (Unified Translucent Titlebar)

struct MacOSWindowGlassConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> ConfigView { ConfigView() }
    func updateNSView(_ nsView: ConfigView, context: Context) { nsView.configureWindowIfNeeded() }

    final class ConfigView: NSView {
        private var configuredWindowNumber: Int?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureWindowIfNeeded()
        }

        func configureWindowIfNeeded() {
            guard let window, configuredWindowNumber != window.windowNumber else { return }
            configuredWindowNumber = window.windowNumber
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.toolbarStyle = .unified
            window.isOpaque = false
            window.backgroundColor = .clear
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
        }
    }
}

// MARK: - Authentic Behind-Window / Sidebar Vibrancy Backdrop

struct MacOSVibrantBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    var emphasized: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.state = .followsWindowActiveState
        view.material = material
        view.blendingMode = blendingMode
        view.isEmphasized = emphasized
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        if view.material != material { view.material = material }
        if view.blendingMode != blendingMode { view.blendingMode = blendingMode }
        if view.isEmphasized != emphasized { view.isEmphasized = emphasized }
    }
}

// MARK: - Native macOS 26 Liquid Glass Primitives (with macOS 14/15 Material Fallback)

enum DECTGlassVariant {
    case regular
    case clear
}

struct DECTGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 10, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private struct DECTGlassModifier<S: InsettableShape>: ViewModifier {
    let variant: DECTGlassVariant
    let tint: Color?
    let interactive: Bool
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let base: Glass = variant == .clear ? .clear : .regular
            let tinted = tint.map { base.tint($0) } ?? base
            let finalGlass = interactive ? tinted.interactive() : tinted
            content.glassEffect(finalGlass, in: shape)
        } else {
            content
                .background {
                    shape
                        .fill(variant == .clear ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.thinMaterial))
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(colorScheme == .dark ? 0.16 : 0.11))
                            }
                        }
                        .overlay {
                            shape.strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(colorScheme == .dark ? 0.24 : 0.65),
                                        Color.white.opacity(colorScheme == .dark ? 0.05 : 0.14)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                        }
                }
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.07), radius: 8, y: 3)
        }
    }
}

private struct DECTGlassButtonModifier: ViewModifier {
    let prominent: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                content
                    .buttonStyle(.glassProminent)
                    .tint(tint)
            } else {
                content
                    .buttonStyle(.glass)
                    .tint(tint)
            }
        } else {
            if prominent {
                content
                    .buttonStyle(.borderedProminent)
                    .tint(tint)
            } else {
                content
                    .buttonStyle(.bordered)
                    .tint(tint)
            }
        }
    }
}

private struct DECTSoftScrollEdgeModifier: ViewModifier {
    let edges: Edge.Set

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            content
        }
    }
}

extension ToolbarContent {
    @ToolbarContentBuilder
    func dectToolbarNoSharedBackground() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

extension View {
    func dectGlass<S: InsettableShape>(
        _ variant: DECTGlassVariant = .regular,
        tint: Color? = nil,
        interactive: Bool = false,
        in shape: S = Capsule()
    ) -> some View {
        modifier(DECTGlassModifier(variant: variant, tint: tint, interactive: interactive, shape: shape))
    }

    func dectGlassRect(
        _ variant: DECTGlassVariant = .regular,
        cornerRadius: CGFloat = 12,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(DECTGlassModifier(
            variant: variant,
            tint: tint,
            interactive: interactive,
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ))
    }

    func dectGlassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        modifier(DECTGlassButtonModifier(prominent: prominent, tint: tint))
    }

    func dectSoftScrollEdges(_ edges: Edge.Set = .all) -> some View {
        modifier(DECTSoftScrollEdgeModifier(edges: edges))
    }

    /// Elevated macOS content card surface (Tahoe floating document pane look).
    func dectContentSurface(cornerRadius: CGFloat = 12) -> some View {
        self
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 5, y: 1.5)
    }

    /// Translucent floating sidebar surface (Finder / Mail Tahoe style).
    func dectSidebarSurface(cornerRadius: CGFloat = 12) -> some View {
        self
            .background {
                MacOSVibrantBackdrop(material: .sidebar, blendingMode: .withinWindow)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
    }

    /// Translucent inset card inside inspector or settings sheets.
    func dectGroupedCard(cornerRadius: CGFloat = 10, padding: CGFloat = 12) -> some View {
        self
            .padding(padding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
            )
    }
}

// MARK: - Native Liquid Glass Section Navigation Switcher (Toolbar Principal)

struct DECTSectionItem: Identifiable, Equatable {
    let id: String
    let label: String
    let symbol: String
}

struct LiquidGlassSectionSwitcher: View {
    @Binding var selection: String
    let cloudSelected: Bool
    let scheduleAvailable: Bool
    @Namespace private var thumbNamespace
    @State private var hoveredID: String?

    static let cloudSections: Set<String> = ["tables", "compare", "audio"]

    private var items: [DECTSectionItem] {
        var list: [DECTSectionItem] = [
            DECTSectionItem(id: "tables", label: "配置表", symbol: "tablecells"),
        ]
        if scheduleAvailable {
            list.append(DECTSectionItem(id: "schedule", label: "活动排期", symbol: "calendar.day.timeline.left"))
        }
        list.append(contentsOf: [
            DECTSectionItem(id: "compare", label: "表格对比", symbol: "arrow.left.arrow.right"),
            DECTSectionItem(id: "language", label: "多语言", symbol: "character.book.closed"),
            DECTSectionItem(id: "audio", label: "音频", symbol: "waveform"),
            DECTSectionItem(id: "export", label: "导表日志", symbol: "terminal"),
        ])
        return list
    }

    var body: some View {
        DECTGlassContainer(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(items) { item in
                    let isSelected = selection == item.id
                    let enabled = !cloudSelected || Self.cloudSections.contains(item.id)
                    Button {
                        guard enabled else { return }
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            selection = item.id
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .symbolRenderingMode(.hierarchical)
                            Text(item.label)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .foregroundStyle(
                            !enabled ? Color.secondary.opacity(0.45)
                                : (isSelected ? Color.accentColor : Color.primary.opacity(0.84))
                        )
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.15))
                                    .overlay(
                                        Capsule().strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
                                    )
                                    .matchedGeometryEffect(id: "activeSectionThumb", in: thumbNamespace)
                            } else if hoveredID == item.id && enabled {
                                Capsule().fill(Color.primary.opacity(0.06))
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .onHover { isOver in
                        hoveredID = isOver ? item.id : (hoveredID == item.id ? nil : hoveredID)
                    }
                }
            }
            .padding(3)
            .dectGlass(.regular, in: Capsule())
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("工作区")
    }
}

// MARK: - Unified Spotlight / Finder Style Glass Search Field

struct GlassSearchField: View {
    let placeholder: String
    @Binding var text: String
    var onSubmit: (() -> Void)? = nil
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(focused ? Color.accentColor : Color.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($focused)
                .onSubmit { onSubmit?() }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(.quaternary.opacity(0.65), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(focused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: focused ? 1.2 : 0.75)
        )
        .animation(.easeOut(duration: 0.14), value: focused)
    }
}

// MARK: - Consistent Apple HIG Modal Sheet Header

struct GlassSheetHeader: View {
    let title: String
    let subtitle: String?
    let symbol: String
    var tint: Color = .accentColor
    var trailing: AnyView? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(tint.opacity(0.25), lineWidth: 0.75)
                    )
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let trailing { trailing }
        }
    }
}

// MARK: - Compact Status / Count Capsule Badge

struct GlassStatusPill: View {
    let text: String
    var symbol: String? = nil
    var color: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.22), lineWidth: 0.6))
    }
}
