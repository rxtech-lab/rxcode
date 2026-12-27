import RxCodeCore
import SwiftUI

public struct AgentSettingsHeader<Install: View>: View {
    let subtitle: Text
    let refreshing: Bool
    let refresh: () -> Void
    let install: Install

    public init(subtitle: Text, refreshing: Bool, refresh: @escaping () -> Void, @ViewBuilder install: () -> Install) {
        self.subtitle = subtitle
        self.refreshing = refreshing
        self.refresh = refresh
        self.install = install()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agent").font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                    #if os(macOS)
                    subtitle.font(.system(size: ClaudeTheme.size(11))).foregroundStyle(.secondary)
                    #endif
                }
                Spacer()
                Button(action: refresh) {
                    Group {
                        if refreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                    }.frame(width: 16, height: 16)
                }
                .disabled(refreshing)
                .help("Refresh agents and check for updates")
                .accessibilityLabel("Check for Updates")
                install
            }
            #if os(iOS)
            subtitle.font(.subheadline).foregroundStyle(.secondary)
            #endif
        }
    }
}

#if os(macOS)
/// Rounded icon tile used by agent rows and install sheets.
public struct AgentClientIconTile: View {
    public enum Glyph {
        case asset(String)
        case remote(String?)
        case symbol(String, Color)
    }

    let glyph: Glyph
    var size: CGFloat = 32

    public init(glyph: Glyph, size: CGFloat = 32) {
        self.glyph = glyph
        self.size = size
    }

    public var body: some View {
        Group {
            switch glyph {
            case .asset(let name):
                if let image = NSImage(named: name) {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                        .padding(size * 0.19)
                } else {
                    Image(systemName: "terminal").foregroundStyle(.secondary)
                }
            case .remote(let url):
                ACPIconView(url: url, size: size * 0.56)
            case .symbol(let name, let color):
                Image(systemName: name)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: size * 0.26))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.26)
                .strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 1)
        )
        .accessibilityHidden(true)
    }
}
#endif

public struct AgentClientTitle: View {
    let name: String
    let version: String?
    let tags: [String]

    public init(_ name: String, version: String?, tags: [String]) {
        self.name = name
        self.version = version
        self.tags = tags
    }

    public var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: name)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                .lineLimit(1)
            if let version, !version.isEmpty {
                AgentClientTag(text: version.hasPrefix("v") ? version : "v\(version)", monospaced: true).lineLimit(1)
            }
            ForEach(tags, id: \.self) { AgentClientTag(text: $0).lineLimit(1) }
        }
    }
}

public struct AgentClientPath: View {
    let path: String
    public init(_ path: String) { self.path = path }

    public var body: some View {
        Text(verbatim: path)
            .font(.system(size: ClaudeTheme.size(10), design: .monospaced))
            .foregroundStyle(ClaudeTheme.textTertiary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

// MARK: - Card Chrome

/// Shared row chrome for every agent in Settings → Agent, so the RxCode Agent,
/// Claude Code, Codex, Google Antigravity and ACP clients read as one list.
public struct AgentSettingsCard<Icon: View, Content: View, Trailing: View>: View {
    @ViewBuilder var icon: Icon
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    public init(@ViewBuilder icon: () -> Icon, @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.icon = icon()
        self.content = content()
        self.trailing = trailing()
    }

    public var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                icon
                VStack(alignment: .leading, spacing: 4) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) { trailing }
        }
        .padding(12)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ClaudeTheme.border))
        #else
        HStack(alignment: .center, spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 4) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) { trailing }
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
        #endif
    }
}

/// Small capsule tag such as a version number or launch kind.
public struct AgentClientTag: View {
    let text: String
    var monospaced = false

    public init(text: String, monospaced: Bool = false) {
        self.text = text
        self.monospaced = monospaced
    }

    public var body: some View {
        Text(verbatim: text)
            .font(.system(size: ClaudeTheme.size(10), weight: .medium, design: monospaced ? .monospaced : .default))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(ClaudeTheme.surfaceSecondary, in: Capsule())
    }
}

/// Status dot plus label, e.g. "Signed in".
public struct AgentClientStatusLabel: View {
    let text: String
    let color: Color

    public init(text: String, color: Color) {
        self.text = text
        self.color = color
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(verbatim: text)
        }
        .font(.system(size: ClaudeTheme.size(11)))
        .foregroundStyle(.secondary)
    }
}

// MARK: - Update Button

/// Prominent pill that offers an available update.
public struct AgentUpdateButton: View {
    let version: String
    let action: () -> Void
    @State private var hovering = false

    public init(version: String, action: @escaping () -> Void) {
        self.version = version
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                Text("Update")
                    .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                Text(verbatim: version)
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium).monospacedDigit())
                    .opacity(0.85)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(
                    LinearGradient(
                        colors: [ClaudeTheme.statusSuccess, ClaudeTheme.statusSuccess.mix(with: .black, by: 0.18)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
            )
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: ClaudeTheme.statusSuccess.opacity(hovering ? 0.45 : 0.25), radius: hovering ? 6 : 3, y: 1)
            .brightness(hovering ? 0.05 : 0)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("Update to \(version)")
        .accessibilityLabel("Update to \(version)")
    }
}

// MARK: - Accounts

/// Circular monogram for an agent account.
public struct AgentAccountAvatar: View {
    let name: String
    var size: CGFloat = 18

    private var initial: String {
        name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
    }

    private var tint: Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .cyan]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[hash % palette.count]
    }

    public init(name: String, size: CGFloat = 18) {
        self.name = name
        self.size = size
    }

    public var body: some View {
        Text(verbatim: initial)
            .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                Circle().fill(LinearGradient(colors: [tint.opacity(0.95), tint.mix(with: .black, by: 0.25)],
                                             startPoint: .top, endPoint: .bottom))
            )
            .accessibilityHidden(true)
    }
}

public struct AgentAccountLabel: View {
    let name: String
    public init(name: String) { self.name = name }
    public var body: some View {
        HStack(spacing: 6) {
            AgentAccountAvatar(name: name, size: 16)
            Text(verbatim: name)
                .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: 110, alignment: .leading)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: ClaudeTheme.size(8), weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(ClaudeTheme.surfaceSecondary, in: Capsule())
        .overlay(Capsule().strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 1))
        .contentShape(Capsule())
    }
}
