import SwiftUI

// Cross-platform screen chrome (title + leading/trailing actions).
//
// On **iOS** this maps to the native `.toolbar` (a single `ToolbarItemGroup` per
// side — never multiple `ToolbarItem`s, which on macOS can crash NSToolbar).
//
// On **macOS** we do NOT use `.toolbar` at all: the AppKit NSToolbar bridge
// crashes intermittently (`-[NSToolbar _insertNewItemWithItemIdentifier:]`) when
// the NavigationSplitView detail swaps toolbars during navigation. Instead each
// screen draws its own themed header bar in-content, which also themes correctly.

extension View {
    /// Keeps content in a centered column on a wide screen (iPad, Mac).
    ///
    /// The transcript ran the full 1,032 pt of a 13" iPad: the question hugged
    /// the right edge, the answer the left, with a screen of nothing between
    /// them. 720 pt is the web's own chat width; below it — every iPhone — this
    /// changes nothing.
    func readableColumn(_ width: CGFloat = 720) -> some View {
        frame(maxWidth: width).frame(maxWidth: .infinity)
    }

    /// Makes a navigation bar adopt the theme (iOS): a solid themed background +
    /// a matching bar color scheme, so the title/buttons stay legible no matter
    /// the device's system appearance. Fixes "light theme, dark menu, blue
    /// selectors" where a sheet's `List`/nav bar fell back to system styling.
    @ViewBuilder
    func themedNavBar(_ theme: Theme) -> some View {
        #if os(iOS)
        self
            .toolbarBackground(theme.bg, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(theme.isDark ? .dark : .light, for: .navigationBar)
        #else
        self
        #endif
    }

    @ViewBuilder
    func screenChrome<L: View, T: View>(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder leading: () -> L = { EmptyView() },
        @ViewBuilder trailing: () -> T = { EmptyView() }
    ) -> some View {
        #if os(macOS)
        ScreenChromeContainer(title: title, subtitle: subtitle,
                              leading: leading(), trailing: trailing(), content: self)
        #else
        self
            .navigationTitle(LocalizedStringKey(title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) { leading() }
                ToolbarItemGroup(placement: .topBarTrailing) { trailing() }
            }
        #endif
    }
}

extension View {
    /// `.searchable` on iOS. On macOS `.searchable` routes through the same crashy
    /// NSToolbar bridge, so we render a themed in-content search field instead.
    @ViewBuilder
    func odySearchable(text: Binding<String>, prompt: String) -> some View {
        #if os(macOS)
        VStack(spacing: 0) {
            MacSearchField(text: text, prompt: prompt)
            self
        }
        #else
        self.searchable(text: text, prompt: LocalizedStringKey(prompt))
        #endif
    }
}

#if os(macOS)
struct MacSearchField: View {
    @Binding var text: String
    let prompt: String
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.secondaryText)
                .font(.ody(size: 12))
            TextField(LocalizedStringKey(prompt), text: $text)
                .textFieldStyle(.plain)
                .font(.ody(.subheadline))
                .foregroundStyle(theme.fg)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct ScreenChromeContainer<L: View, T: View, C: View>: View {
    let title: String
    let subtitle: String?
    let leading: L
    let trailing: T
    let content: C
    @Environment(\.theme) private var theme
    @Environment(\.paneControls) private var pane

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                leading
                // Split-view pane controls (only present when this screen is a
                // column in the workspace): close + expand-to-corner. Kept on the
                // LEADING edge so they stay visible even when a narrow split
                // column's right edge is clipped (and it mirrors the mac's
                // top-left red close button).
                if pane.onClose != nil || pane.onExpand != nil {
                    HStack(spacing: 7) {
                        if let close = pane.onClose {
                            Button(action: close) {
                                Image(systemName: "xmark.circle.fill").font(.ody(size: 14))
                            }
                            .buttonStyle(.plain).foregroundStyle(theme.accent)
                            .help("Fechar painel")
                        }
                        if let expand = pane.onExpand {
                            Button(action: expand) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.ody(size: 11))
                            }
                            .buttonStyle(.plain).foregroundStyle(theme.secondaryText)
                            .help("Expandir / jogar pro canto")
                        }
                    }
                    .padding(.trailing, 2)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(LocalizedStringKey(title))
                        .font(.ody(.headline))
                        .foregroundStyle(theme.fg)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(LocalizedStringKey(subtitle))
                            .font(.ody(size: 10))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 46)
            .background(theme.bg)
            Divider().overlay(theme.border)
            content
        }
    }
}
#endif

// MARK: - Pane controls (Odysseus workspace parity; unused defaults here)

struct PaneControls {
    var onExpand: (() -> Void)?
    var onClose: (() -> Void)?
}

private struct PaneControlsKey: EnvironmentKey {
    static let defaultValue = PaneControls()
}

extension EnvironmentValues {
    var paneControls: PaneControls {
        get { self[PaneControlsKey.self] }
        set { self[PaneControlsKey.self] = newValue }
    }
}

/// The look of a filled primary button (Entrar, Gerar imagem, Verificar…).
/// Enabled: the accent's fill tone with white or dark text at ≥ 4.5:1 (see
/// `Theme.accentFill`). Disabled: a neutral surface with a border and the
/// secondary text colour (≥ 4.6:1 on it) — the old 60% opacity over the accent
/// left the label at 2.56:1, and 1.76:1 on Gerar imagem (UX review, 2026-12-08).
struct PrimaryFill: ViewModifier {
    let theme: Theme
    var enabled = true
    func body(content: Content) -> some View {
        content
            .foregroundStyle(enabled ? theme.onAccent : theme.secondaryText)
            .background(enabled ? theme.accentFill : theme.panel,
                        in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control)
                .stroke(theme.border, lineWidth: enabled ? 0 : 1))
    }
}

extension View {
    func primaryFill(_ theme: Theme, enabled: Bool = true) -> some View {
        modifier(PrimaryFill(theme: theme, enabled: enabled))
    }
}
