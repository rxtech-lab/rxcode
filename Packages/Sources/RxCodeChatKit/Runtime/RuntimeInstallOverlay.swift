import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeInstallActivity {
    var progress: RuntimeInstallation.Progress?
    var refreshing = false
    let started = Date()

    var fraction: Double? {
        guard !refreshing, let progress, progress.phase == .downloading,
              let bytes = progress.downloadedBytes, bytes >= 0,
              let total = progress.totalBytes, total > 0, bytes <= total else { return nil }
        return Double(bytes) / Double(total)
    }

    var stage: LocalizedStringKey {
        if refreshing { return "Refreshing agents…" }
        switch progress?.phase {
        case .resolving: return "Checking release…"
        case .downloading: return "Downloading…"
        case .extracting: return "Unpacking files…"
        case .installing: return "Installing files…"
        case .verifying: return "Checking executable…"
        case nil: return "Waiting for the runtime…"
        }
    }
}

struct RuntimeInstallOverlay: View {
    let title: LocalizedStringKey
    let installation: RuntimeInstallActivity

    var body: some View {
        let fraction = installation.fraction
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(installation.stage)
                Spacer(minLength: 8)
                if let fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                        .fontWeight(.medium)
                } else {
                    Text(installation.started, style: .timer).multilineTextAlignment(.trailing)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
            }
            .font(.callout)
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .accessibilityLabel(Text(installation.stage))
                .animation(.linear(duration: 0.3), value: fraction)
            if let progress = installation.progress, !installation.refreshing {
                details(progress)
                    .font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
        .monospacedDigit()
        .foregroundStyle(ClaudeTheme.textPrimary)
        .padding(20)
        .frame(maxWidth: 340)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .fill(ClaudeTheme.surfaceElevated)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
                .shadow(color: ClaudeTheme.shadowColor, radius: 16, y: 6)
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder private func details(_ progress: RuntimeInstallation.Progress) -> some View {
        if let bytes = progress.downloadedBytes, progress.phase == .downloading {
            HStack {
                if let total = progress.totalBytes, installation.fraction != nil {
                    Text("\(size(bytes)) of \(size(total))")
                } else {
                    Text("\(size(bytes)) downloaded")
                }
                Spacer(minLength: 8)
                if let rate = progress.bytesPerSecond, rate > 0 {
                    Text("\(size(rate))/s")
                }
            }
        } else if progress.phase == .extracting {
            Label("Download complete", systemImage: "checkmark.circle.fill")
                .symbolRenderingMode(.multicolor)
        } else if let count = progress.packagesFetched {
            Text(count == 1 ? "1 package fetched" : "\(count) packages fetched")
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
