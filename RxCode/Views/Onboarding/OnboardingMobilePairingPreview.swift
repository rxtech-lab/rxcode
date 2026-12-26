import RxCodeCore
import SwiftUI

struct MobilePairingPreview: View {
    let downloadLinks: DownloadLinks?
    let isLoadingDownloads: Bool
    let pairedDeviceName: String?
    let onPair: () -> Void

    private var hasDownloadOptions: Bool {
        guard let links = downloadLinks else { return false }
        let urls = [
            links.ios.appStoreURL,
            links.android.playStoreURL,
            links.android.apkURL
        ]
        return urls.contains { !$0.isEmpty }
    }

    private var showDownloadPanel: Bool {
        isLoadingDownloads || hasDownloadOptions
    }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            pairingPanel
            if showDownloadPanel {
                downloadPanel
            }
        }
        .frame(maxWidth: 640)
    }

    private var pairingPanel: some View {
        VStack(spacing: 16) {
            Image(systemName: pairedDeviceName == nil ? "laptopcomputer.and.iphone" : "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(ClaudeTheme.accent)
            if let pairedDeviceName {
                Text("\(pairedDeviceName) is paired")
                    .font(.headline)
            }
            Button("Pair new device", action: onPair)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeTheme.codeBackground, in: RoundedRectangle(cornerRadius: 18))
    }

    private var downloadPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "iphone.gen3")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)
                Text("Install the app")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
            }

            if isLoadingDownloads {
                ProgressView()
                    .controlSize(.small)
                    .padding(.vertical, 8)
            } else if let links = downloadLinks {
                downloadButtons(links: links)
            } else {
                Text("Download links unavailable. Visit rxlab.app to install the mobile app.")
                    .font(.system(size: 11))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }

            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(ClaudeTheme.codeBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func downloadButtons(links: DownloadLinks) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url = URL(string: links.ios.appStoreURL), !links.ios.appStoreURL.isEmpty {
                downloadLinkButton(
                    icon: "applelogo",
                    label: LocalizedStringKey("Download for iOS"),
                    sublabel: links.ios.version,
                    url: url
                )
            }
            if let url = URL(string: links.android.playStoreURL), !links.android.playStoreURL.isEmpty {
                downloadLinkButton(
                    icon: "smartphone",
                    label: LocalizedStringKey("Get it on Google Play"),
                    sublabel: links.android.version,
                    url: url
                )
            }
            if let url = URL(string: links.android.apkURL), !links.android.apkURL.isEmpty {
                downloadLinkButton(
                    icon: "arrow.down.circle",
                    label: LocalizedStringKey("Download APK"),
                    sublabel: links.android.version,
                    url: url
                )
            }
        }
    }

    private func downloadLinkButton(icon: String, label: LocalizedStringKey, sublabel: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.system(size: 12, weight: .semibold))
                    if !sublabel.isEmpty {
                        Text(verbatim: sublabel)
                            .font(.system(size: 10))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                }
                Spacer()
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 11))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
            .foregroundStyle(ClaudeTheme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Download links model

struct DownloadLinks: Decodable, Sendable {
    struct IOS: Decodable, Sendable {
        let appStoreURL: String
        let testflightURL: String
        let version: String
    }
    struct Android: Decodable, Sendable {
        let playStoreURL: String
        let apkURL: String
        let version: String
    }
    let ios: IOS
    let android: Android

    private static let endpoint = URL(string: "https://rxlab.app/api/download")!

    static func fetch() async -> DownloadLinks? {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 6
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            return try JSONDecoder().decode(DownloadLinks.self, from: data)
        } catch {
            return nil
        }
    }
}
