import AppKit
import SwiftUI

// MARK: - Native macOS Window Chrome Configurator & Glass Tint Mode

enum DECTGlassTintMode: String, CaseIterable, Identifiable {
    case standard = "standard"
    case clear = "clear"
    case tinted = "tinted"

    static let storageKey = "dectGlassTintMode"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "标准柔光（默认）"
        case .clear: return "通透液态玻璃"
        case .tinted: return "柔雾高对比"
        }
    }
}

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

// MARK: - Liquid Glass Primitives (Respects Tint Mode & Accessibility Reduce Transparency)

enum DECTGlassVariant {
    case regular
    case clear
}

struct DECTGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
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
    @AppStorage(DECTGlassTintMode.storageKey) private var tintModeRaw = DECTGlassTintMode.standard.rawValue
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    private var effectiveMode: DECTGlassTintMode {
        if reduceTransparency { return .tinted }
        return DECTGlassTintMode(rawValue: tintModeRaw) ?? .standard
    }

    func body(content: Content) -> some View {
        if effectiveMode == .tinted {
            content
                .background {
                    shape
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(colorScheme == .dark ? 0.22 : 0.14))
                            }
                        }
                        .overlay {
                            shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
                        }
                }
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.06), radius: 4, y: 1.5)
        } else if #available(macOS 26.0, *) {
            let useClear = (effectiveMode == .clear || variant == .clear)
            let base: Glass = useClear ? .clear : .regular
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
    @AppStorage(DECTGlassTintMode.storageKey) private var tintModeRaw = DECTGlassTintMode.standard.rawValue
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var useSolidStyle: Bool {
        reduceTransparency || tintModeRaw == DECTGlassTintMode.tinted.rawValue
    }

    func body(content: Content) -> some View {
        if !useSolidStyle, #available(macOS 26.0, *) {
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

    /// Clean elevated document surface card.
    func dectContentSurface(cornerRadius: CGFloat = 12) -> some View {
        self
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.045), radius: 5, y: 1.5)
    }

    /// Clean elevated sidebar card surface matching the workspace card palette (no muddy gray slab).
    func dectSidebarSurface(cornerRadius: CGFloat = 12) -> some View {
        self
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.045), radius: 5, y: 1.5)
    }

    /// Subtle grouped inset card inside headers, inspectors, or settings sheets.
    func dectGroupedCard(cornerRadius: CGFloat = 10, padding: CGFloat = 12) -> some View {
        self
            .padding(padding)
            .background(Color.primary.opacity(0.032), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
            )
    }
}

// MARK: - Borderless Split Container (Eliminates AppKit NSSplitView Black Line Without Changing Layout)

struct DECTCardSplitView<Sidebar: View, Detail: View>: View {
    let storageKey: String
    let defaultWidth: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    var gap: CGFloat = 8
    var showsHairlineInZeroGap: Bool = false
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    @AppStorage private var storedWidth: Double
    @GestureState private var dragOffset: CGFloat = 0
    @State private var hoveringHandle = false

    init(
        storageKey: String,
        defaultWidth: CGFloat = 256,
        minWidth: CGFloat = 220,
        maxWidth: CGFloat = 340,
        gap: CGFloat = 8,
        showsHairlineInZeroGap: Bool = false,
        @ViewBuilder sidebar: @escaping () -> Sidebar,
        @ViewBuilder detail: @escaping () -> Detail
    ) {
        self.storageKey = storageKey
        self.defaultWidth = defaultWidth
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.gap = gap
        self.showsHairlineInZeroGap = showsHairlineInZeroGap
        self.sidebar = sidebar
        self.detail = detail
        self._storedWidth = AppStorage(wrappedValue: Double(defaultWidth), storageKey)
    }

    private func clamped(_ width: CGFloat, totalWidth: CGFloat) -> CGFloat {
        let upper = min(maxWidth, max(minWidth, totalWidth - 420))
        return min(max(width, minWidth), upper)
    }

    var body: some View {
        GeometryReader { geo in
            let baseWidth = clamped(CGFloat(storedWidth.isFinite ? storedWidth : Double(defaultWidth)), totalWidth: geo.size.width)
            let liveWidth = clamped(baseWidth + dragOffset, totalWidth: geo.size.width)
            let dividerSpace = showsHairlineInZeroGap ? max(1, gap) : gap

            HStack(spacing: 0) {
                sidebar()
                    .frame(width: liveWidth, height: geo.size.height)

                ZStack {
                    if showsHairlineInZeroGap {
                        Rectangle()
                            .fill(hoveringHandle || dragOffset != 0 ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor).opacity(0.55))
                            .frame(width: hoveringHandle || dragOffset != 0 ? 2 : 1)
                    } else {
                        Color.clear
                        Capsule()
                            .fill(hoveringHandle || dragOffset != 0 ? Color.accentColor.opacity(0.65) : Color.clear)
                            .frame(width: 3, height: 30)
                            .animation(.easeOut(duration: 0.14), value: hoveringHandle)
                    }
                }
                .frame(width: dividerSpace, height: geo.size.height)
                .overlay {
                    Color.clear
                        .frame(width: max(8, dividerSpace), height: geo.size.height)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .updating($dragOffset) { value, state, _ in
                                    state = value.translation.width
                                }
                                .onEnded { value in
                                    storedWidth = Double(clamped(baseWidth + value.translation.width, totalWidth: geo.size.width))
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                storedWidth = Double(defaultWidth)
                            }
                        }
                        .onHover { over in
                            hoveringHandle = over
                            (over ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
                        }
                        .onDisappear {
                            if hoveringHandle { NSCursor.arrow.set() }
                        }
                        .help("拖动调整分栏宽度 · 双击恢复默认宽度")
                }
                .zIndex(2)

                detail()
                    .frame(width: max(0, geo.size.width - liveWidth - dividerSpace), height: geo.size.height)
            }
        }
    }
}

// MARK: - Semantic Table Icon (Restored Distinct Hue & Contrast)

struct GoldenGateSidebarIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 13

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color)
            .frame(width: 18, height: 18)
    }

    static func forTable(name: String, relativePath: String) -> GoldenGateSidebarIcon {
        let lowerName = name.lowercased()
        let lowerPath = relativePath.lowercased()
        if lowerName.contains("language") {
            return GoldenGateSidebarIcon(symbol: "character.book.closed.fill", color: .teal)
        }
        if lowerPath.hasPrefix("ab/") || lowerPath.contains("/ab/") {
            return GoldenGateSidebarIcon(symbol: "square.on.square.fill", color: .purple)
        }
        if lowerName.contains("activity") || lowerName.contains("battlepass") || lowerName.contains("season") {
            return GoldenGateSidebarIcon(symbol: "calendar.badge.clock", color: .orange)
        }
        if lowerName.contains("level") {
            return GoldenGateSidebarIcon(symbol: "square.grid.3x3.fill", color: .indigo)
        }
        if lowerName.contains("item") || lowerName.contains("reward") || lowerName.contains("shop") {
            return GoldenGateSidebarIcon(symbol: "shippingbox.fill", color: .mint)
        }
        return GoldenGateSidebarIcon(symbol: "tablecells.fill", color: .accentColor)
    }
}

// MARK: - Modern Filter Toggle Chip

struct GlassFilterChip: View {
    let label: String
    @Binding var isOn: Bool
    var symbol: String? = nil
    var tint: Color = .accentColor
    @State private var hovering = false

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.14)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 12)
                } else if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 11)
                }
                Text(label)
                    .font(.system(size: 12.5, weight: isOn ? .semibold : .regular))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(isOn ? tint : Color.primary.opacity(hovering ? 0.94 : 0.78))
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background {
                if isOn {
                    Capsule()
                        .fill(tint.opacity(0.15))
                        .overlay(Capsule().strokeBorder(tint.opacity(0.36), lineWidth: 0.8))
                } else {
                    Capsule()
                        .fill(Color.primary.opacity(hovering ? 0.075 : 0.045))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.65))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Toolbar Section Switcher (High-Contrast Active Thumb + Semantic Tint)

struct DECTSectionItem: Identifiable, Equatable {
    let id: String
    let label: String
    let symbol: String
    let hue: Color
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
            DECTSectionItem(id: "tables", label: "配置表", symbol: "tablecells", hue: .accentColor),
        ]
        if scheduleAvailable {
            list.append(DECTSectionItem(id: "schedule", label: "活动排期", symbol: "calendar.day.timeline.left", hue: .orange))
        }
        list.append(contentsOf: [
            DECTSectionItem(id: "compare", label: "表格对比", symbol: "arrow.left.arrow.right", hue: .purple),
            DECTSectionItem(id: "language", label: "多语言", symbol: "character.book.closed", hue: .teal),
            DECTSectionItem(id: "audio", label: "音频", symbol: "waveform", hue: .pink),
            DECTSectionItem(id: "export", label: "导表日志", symbol: "terminal", hue: .green),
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
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                            selection = item.id
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(!enabled ? Color.secondary.opacity(0.4) : (isSelected ? item.hue : Color.secondary))
                            Text(item.label)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(!enabled ? Color.secondary.opacity(0.4) : (isSelected ? Color.primary : Color.primary.opacity(0.84)))
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .overlay(
                                        Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                                    )
                                    .shadow(color: Color.black.opacity(0.09), radius: 2.5, y: 1)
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
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(focused ? Color.accentColor : Color.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($focused)
                .onSubmit { onSubmit?() }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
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
                    .font(.system(size: 16.5, weight: .semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 13))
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
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.22), lineWidth: 0.6))
    }
}
