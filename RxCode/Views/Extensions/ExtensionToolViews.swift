import SwiftUI

struct MarketplaceReleaseRow: View {
    let name: String
    let version: String
    let publisher: String
    let compatibility: String
    let access: String
    let action: String
    let select: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: name == "MotionSwift" ? "film.stack" : "puzzlepiece.extension")
                .font(.title).foregroundStyle(.tint)
                .frame(width: 48, height: 48)
                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(verbatim: name).font(.headline)
                    Text(verbatim: version).foregroundStyle(.secondary)
                }
                Text(verbatim: publisher + " · " + compatibility).foregroundStyle(.secondary)
                Text(verbatim: access).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(action, action: select).buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }
}

struct ExtensionRenderBanner: View {
    let composition: String
    let percent: Int
    let message: String?
    let file: URL?
    let running: Bool
    let cancel: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: file == nil ? "film" : "play.rectangle.fill")
                .font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: file?.lastPathComponent ?? composition).font(.headline)
                if let message {
                    Text(verbatim: message).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                } else if running {
                    ProgressView(value: Double(percent), total: 100)
                } else {
                    Text("MP4 · Render complete").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if running && file == nil {
                Text("\(percent)%").monospacedDigit()
                Button("Cancel", action: cancel).disabled(message != nil)
            } else {
                if let file { Button("Open") { NSWorkspace.shared.open(file) }.buttonStyle(.borderedProminent) }
                Button("Dismiss", systemImage: "xmark", action: dismiss).labelsHidden().buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
