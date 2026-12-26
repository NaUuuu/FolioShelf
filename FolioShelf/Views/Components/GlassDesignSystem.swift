import SwiftUI
import UIKit

// MARK: - iOS 27 Liquid Glass Palette & Materials

enum FolioTheme {
    static let accent = Color("AccentColor")

    static func canvasBackground(for scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color(red: 0.055, green: 0.06, blue: 0.075),
                    Color(red: 0.08, green: 0.085, blue: 0.105),
                    Color(red: 0.05, green: 0.055, blue: 0.07)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color(red: 0.985, green: 0.980, blue: 0.970),
                    Color(red: 0.962, green: 0.958, blue: 0.950),
                    Color(red: 0.978, green: 0.975, blue: 0.970)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    static func cardFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.075) : Color.white.opacity(0.78)
    }

    static func pillFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.09) : Color.white.opacity(0.84)
    }

    static func borderGradient(for scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.22),
                    Color.white.opacity(0.06),
                    Color.white.opacity(0.12)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.95),
                    Color.black.opacity(0.045),
                    Color.black.opacity(0.075)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    static func statusColor(for status: ReadStatusOption) -> Color {
        switch status {
        case .unread: return .secondary
        case .inProgress: return .blue
        case .finished: return .green
        case .onHold: return .orange
        case .didNotFinish: return .gray
        }
    }
}

struct LiquidGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 22
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(FolioTheme.cardFill(for: colorScheme))
                    .background(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.ultraThinMaterial)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 0.65)
                    )
                    .shadow(
                        color: colorScheme == .dark ? Color.black.opacity(0.22) : Color.black.opacity(0.035),
                        radius: 10, x: 0, y: 3
                    )
            }
    }
}

struct LiquidGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var isSelected: Bool = false
    var tintColor: Color = FolioTheme.accent

    func body(content: Content) -> some View {
        content
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(tintColor)
                        .overlay(
                            Capsule(style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.24), Color.clear],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.6)
                        )
                        .shadow(color: tintColor.opacity(0.18), radius: 6, x: 0, y: 2)
                } else {
                    Capsule(style: .continuous)
                        .fill(FolioTheme.pillFill(for: colorScheme))
                        .background(
                            Capsule(style: .continuous)
                                .fill(.ultraThinMaterial)
                        )
                        .clipShape(Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 0.6)
                        )
                        .shadow(
                            color: colorScheme == .dark ? Color.black.opacity(0.16) : Color.black.opacity(0.025),
                            radius: 4, x: 0, y: 1.5
                        )
                }
            }
    }
}

extension View {
    func liquidGlassCard(cornerRadius: CGFloat = 22, padding: CGFloat = 16) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, padding: padding))
    }

    func liquidGlassCapsule(isSelected: Bool = false, tint: Color = FolioTheme.accent) -> some View {
        modifier(LiquidGlassCapsuleModifier(isSelected: isSelected, tintColor: tint))
    }
}

// MARK: - Global Clipboard Copy Center & Conflict-Free Long-Press Modifiers

@MainActor
final class CopyFeedbackCenter: ObservableObject {
    static let shared = CopyFeedbackCenter()

    @Published var toastMessage: String?
    private var hideTask: Task<Void, Never>?

    private init() {}

    func copy(_ value: String, label: String? = nil) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        FolioHaptics.success()

        let preview = trimmed.count > 26 ? String(trimmed.prefix(26)) + "…" : trimmed
        let text = label.map { "已复制\($0)：\(preview)" } ?? "已复制：\(preview)"
        showNotice(text)
    }

    func showNotice(_ text: String) {
        hideTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            toastMessage = text
        }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                toastMessage = nil
            }
        }
    }
}

struct CopyToastOverlay: View {
    @ObservedObject private var center = CopyFeedbackCenter.shared

    var body: some View {
        if let msg = center.toastMessage {
            VStack {
                HStack(spacing: 7) {
                    Image(systemName: "doc.on.doc.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FolioTheme.accent)
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .liquidGlassCapsule()
                .shadow(color: Color.black.opacity(0.14), radius: 12, x: 0, y: 4)
                .padding(.top, 10)
                Spacer()
            }
            .allowsHitTesting(false)
            .transition(.move(edge: .top).combined(with: .opacity))
            .zIndex(999)
        }
    }
}

extension View {
    /// Attaches a conflict-free native iOS long-press copy menu (works safely on Buttons, NavigationLinks, and ScrollViews).
    func copyableText(_ value: String, label: String = "", extraActions: [(title: String, value: String, toastLabel: String)] = []) -> some View {
        self.contextMenu {
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    CopyFeedbackCenter.shared.copy(value, label: label.isEmpty ? nil : label)
                } label: {
                    Label(label.isEmpty ? "复制" : "复制\(label)", systemImage: "doc.on.doc")
                }
            }
            ForEach(Array(extraActions.enumerated()), id: \.offset) { _, action in
                if !action.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        CopyFeedbackCenter.shared.copy(action.value, label: action.toastLabel)
                    } label: {
                        Label(action.title, systemImage: "doc.on.doc")
                    }
                }
            }
        }
    }

    /// Attaches a rich multi-field long-press copy menu for any book card.
    func bookCopyContextMenu(_ book: BookSummary) -> some View {
        self.contextMenu {
            Button {
                CopyFeedbackCenter.shared.copy(book.title, label: "书名")
            } label: {
                Label("复制书名", systemImage: "book")
            }

            if !book.authors.isEmpty {
                Button {
                    CopyFeedbackCenter.shared.copy(book.authorsDisplay, label: "作者")
                } label: {
                    Label("复制作者", systemImage: "person")
                }
            }

            if let series = book.series, !series.isEmpty {
                Button {
                    CopyFeedbackCenter.shared.copy(series, label: "系列名")
                } label: {
                    Label("复制系列名", systemImage: "books.vertical")
                }
            }

            if !book.tags.isEmpty {
                Button {
                    CopyFeedbackCenter.shared.copy(book.tags.joined(separator: ", "), label: "标签")
                } label: {
                    Label("复制全部标签", systemImage: "tag")
                }
            }

            if !book.authors.isEmpty {
                Button {
                    CopyFeedbackCenter.shared.copy("\(book.title) - \(book.authorsDisplay)", label: "书名与作者")
                } label: {
                    Label("复制「书名 - 作者」", systemImage: "doc.on.doc")
                }
            }
        }
    }
}

// MARK: - Haptic Helper

enum FolioHaptics {
    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

// MARK: - Route Status Pill

struct RouteStatusPill: View {
    @ObservedObject var routeManager: NetworkRouteManager
    var onTap: (() -> Void)?

    private var statusColor: Color {
        switch routeManager.activeRoute {
        case .lan: return .green
        case .wan: return .blue
        case .detecting: return .orange
        case .offline, .unconfigured: return .red
        }
    }

    var body: some View {
        Button {
            FolioHaptics.light()
            onTap?()
        } label: {
            HStack(spacing: 5) {
                if routeManager.isProbing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                }
                Image(systemName: routeManager.activeRoute.systemImage)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(statusColor)
                Text(routeManager.activeRoute.badgeText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let ms = routeManager.lastLatencyMs, routeManager.activeRoute.isConnected {
                    Text("\(ms)ms")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .liquidGlassCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("网络状态：\(routeManager.activeRoute.badgeText)")
    }
}

// MARK: - Non-Cropping Uniform-Slot Book Cover View

struct BookCoverView: View {
    let coverPath: String?
    let title: String
    let author: String
    var cornerRadius: CGFloat = 10
    var showSpineEffect: Bool = true
    var alignment: Alignment = .bottom
    var localFallbackImage: UIImage? = nil

    @EnvironmentObject private var appState: AppState
    @State private var loadedImage: UIImage?

    private var displayImage: UIImage? {
        loadedImage ?? localFallbackImage
    }

    private var placeholderPalette: [Color] {
        let palettes: [[Color]] = [
            [Color(red: 0.25, green: 0.34, blue: 0.48), Color(red: 0.14, green: 0.19, blue: 0.29)],
            [Color(red: 0.56, green: 0.34, blue: 0.27), Color(red: 0.33, green: 0.18, blue: 0.15)],
            [Color(red: 0.26, green: 0.44, blue: 0.38), Color(red: 0.14, green: 0.25, blue: 0.22)],
            [Color(red: 0.45, green: 0.34, blue: 0.54), Color(red: 0.24, green: 0.18, blue: 0.32)],
            [Color(red: 0.52, green: 0.43, blue: 0.26), Color(red: 0.30, green: 0.24, blue: 0.14)]
        ]
        let hash = abs(title.hashValue)
        return palettes[hash % palettes.count]
    }

    var body: some View {
        // Strict 2:3 container slot ensures uniform grid/shelf geometry with ZERO overlap.
        // Inside, the artwork uses `.scaledToFit()` so NO cover is ever cropped.
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay(alignment: alignment) {
                if let img = displayImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .overlay(alignment: .leading) {
                            if showSpineEffect {
                                LinearGradient(
                                    colors: [
                                        Color.black.opacity(0.20),
                                        Color.white.opacity(0.14),
                                        Color.clear
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 8)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 6, x: 0, y: 3)
                } else {
                    LinearGradient(colors: placeholderPalette, startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(
                            VStack(alignment: .leading, spacing: 5) {
                                Spacer()
                                Text(title)
                                    .font(.system(.caption, design: .serif, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.95))
                                    .lineLimit(3)
                                if !author.isEmpty {
                                    Text(author)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.75))
                                        .lineLimit(1)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.12), radius: 5, x: 0, y: 3)
                }
            }
            .task(id: coverPath) {
                guard let path = coverPath, !path.isEmpty else { return }
                if let cached = appState.api.cachedCoverImage(for: path) {
                    loadedImage = cached
                    return
                }
                let (img, _) = await appState.api.loadCoverImage(relativePath: path)
                if let img {
                    loadedImage = img
                }
            }
    }
}

// MARK: - Single-Line Format Badge Pill

struct FormatBadgePill: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
            )
    }
}

// MARK: - Reading Status Micro Badge

struct ReadStatusBadge: View {
    let status: ReadStatusOption

    var body: some View {
        if status != .unread {
            let color = FolioTheme.statusColor(for: status)
            HStack(spacing: 3) {
                Image(systemName: status.systemImage)
                    .font(.system(size: 8.5, weight: .bold))
                Text(status.title)
                    .font(.system(size: 9, weight: .bold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.14)))
        }
    }
}

// MARK: - Share Sheet (UIActivityViewController)

struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Flow Layout for Tag & Format Chips

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if currentX + size.width > maxWidth && currentX > 0 {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : currentX, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if currentX + size.width > bounds.maxX && currentX > bounds.minX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }
    }
}

// MARK: - Floating Liquid Glass Tab Bar (iOS 27 Style)

enum AppTab: Int, CaseIterable, Identifiable {
    case discover = 0
    case library = 1
    case search = 2
    case downloads = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .discover: return "发现"
        case .library: return "书库"
        case .search: return "搜索"
        case .downloads: return "下载"
        }
    }

    var systemImage: String {
        switch self {
        case .discover: return "sparkles"
        case .library: return "books.vertical.fill"
        case .search: return "magnifyingglass"
        case .downloads: return "arrow.down.circle.fill"
        }
    }
}

struct FloatingGlassTabBar: View {
    @Binding var selection: AppTab
    var downloadsCount: Int
    var onReselect: (AppTab) -> Void
    @Namespace private var tabNamespace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AppTab.allCases) { tab in
                let isSelected = selection == tab
                Button {
                    FolioHaptics.light()
                    if selection == tab {
                        onReselect(tab)
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.80)) {
                            selection = tab
                        }
                    }
                } label: {
                    VStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 18, weight: isSelected ? .semibold : .medium))
                                .symbolRenderingMode(.hierarchical)
                            if tab == .downloads && downloadsCount > 0 {
                                Text(downloadsCount > 99 ? "99+" : "\(downloadsCount)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(FolioTheme.accent))
                                    .offset(x: 11, y: -5)
                            }
                        }
                        Text(tab.title)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    }
                    .foregroundStyle(isSelected ? FolioTheme.accent : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .contentShape(Capsule())
                    .background {
                        if isSelected {
                            Capsule(style: .continuous)
                                .fill(FolioTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.13))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(FolioTheme.accent.opacity(0.24), lineWidth: 0.7)
                                )
                                .matchedGeometryEffect(id: "ACTIVE_TAB_GLASS", in: tabNamespace)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background {
            Capsule(style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.76))
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .clipShape(Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(FolioTheme.borderGradient(for: colorScheme), lineWidth: 0.8)
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.09),
                    radius: 16, x: 0, y: 6
                )
        }
        .contentShape(Capsule())
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }
}
