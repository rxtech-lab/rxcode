import SwiftUI

struct MarketplaceIcon: View {
    let name: String
    let url: URL?
    var size: CGFloat = 48
    var fallback: InstalledExtensionMetadata.Icon = .none

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else if fallback != .none {
                ExtensionIconView(icon: fallback, size: size)
            } else {
                Image(systemName: name == "MotionSwift" ? "film.stack" : "puzzlepiece.extension")
                    .font(.system(size: size * 0.49, weight: .medium)).foregroundStyle(.tint)
            }
        }
        .frame(width: size, height: size)
        .background(.tint.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }
}

struct MarketplacePreview: View {
    let url: URL
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFit().frame(width: 86, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View preview image")
        .sheet(isPresented: $showing) {
            NavigationStack {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFit() }
                    else if phase.error != nil {
                        ContentUnavailableView("Preview unavailable", systemImage: "photo")
                    } else { ProgressView() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .navigationTitle("Extension Preview")
                .toolbar { Button("Done") { showing = false } }
            }
            .frame(minWidth: 600, minHeight: 420)
        }
    }
}

struct MarketplaceReleaseRow: View {
    let iconURL: URL?
    let name: String
    let version: String
    let publisher: String
    let compatibility: String
    let access: String
    let action: String
    let select: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            MarketplaceIcon(name: name, url: iconURL)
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
