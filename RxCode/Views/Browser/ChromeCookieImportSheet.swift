import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

/// Chooses a Chrome profile and optional sites before importing their cookies
/// into the workspace browser. Progress shows as an overlay on the browser.
struct ChromeCookieImportSheet: View {
    @Environment(WorkspaceBrowser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var profileScan: Result<[ChromeProfile], Error>?
    @State private var profileID: ChromeProfile.ID?
    @State private var sites = ""
    @State private var choosingFolder = false
    @State private var scanDirectory = ChromeCookieImporter.chromeDirectory
    @State private var scanID = UUID()

    private var selectedProfile: ChromeProfile? {
        guard case .success(let profiles)? = profileScan else { return nil }
        return profiles.first { $0.id == profileID }
    }

    private var siteFilter: [String] { ChromeCookieImporter.sites(from: sites) }

    var body: some View {
        VStack(spacing: 0) {
            switch profileScan {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failure(let error)?:
                profilesUnavailable("Can’t read Chrome profiles", description: Text(error.localizedDescription))
            case .success(let profiles)? where profiles.isEmpty:
                profilesUnavailable(
                    "No Chrome profiles found",
                    description: Text("Open Chrome and visit a website, or choose the folder that contains your Chrome profiles.")
                )
            case .success(let profiles)?:
                Form {
                    Section {
                        if let tab = browser.selectedTab {
                            LabeledContent("Destination") {
                                Text("\(tab.engine.shortTitle) · \(tab.address?.host ?? tab.title)").lineLimit(1)
                            }
                        }
                        Picker("Profile", selection: $profileID) {
                            ForEach(profiles) { Text($0.name).tag(Optional($0.id)) }
                        }
                        TextField("Sites", text: $sites, prompt: Text("All sites"))
                            .accessibilityIdentifier("chrome-cookie-sites")
                    } footer: {
                        Text("Separate sites with commas, such as github.com, vercel.com. macOS asks before RxCode can read Chrome Safe Storage. Cookies stay on this Mac.")
                            .foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Import Cookies from Chrome")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Import") {
                    guard let profile = selectedProfile, let tab = browser.selectedTab else { return }
                    let sites = siteFilter
                    dismiss()
                    Task {
                        await browser.importChromeCookies(into: tab) {
                            try ChromeCookieImporter.cookies(from: profile, sites: sites)
                        }
                    }
                }
                .disabled(selectedProfile == nil || browser.selectedTab == nil
                          || (!sites.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && siteFilter.isEmpty))
                .accessibilityIdentifier("chrome-cookie-import")
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let directory):
                scanDirectory = directory
                profileScan = nil
                scanID = UUID()
            case .failure(let error):
                profileScan = .failure(error)
            }
        }
        .fileDialogDefaultDirectory(ChromeCookieImporter.chromeDirectory.deletingLastPathComponent())
        .task(id: scanID) {
            let directory = scanDirectory
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ChromeCookieImporter.profiles(in: directory) }
            }.value
            guard !Task.isCancelled else { return }
            profileScan = result
            profileID = (try? result.get())?.first?.id
        }
    }

    private func profilesUnavailable(_ title: LocalizedStringKey, description: Text) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "globe")
        } description: {
            description
        } actions: {
            Button("Choose Chrome Folder…") { choosingFolder = true }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Status overlay for the latest cookie import.
struct CookieImportStatusOverlay: View {
    @Environment(WorkspaceBrowser.self) private var browser

    var body: some View {
        if let status = browser.cookieImportStatus {
            HStack(alignment: .top, spacing: 10) {
                switch status {
                case .importing:
                    ProgressView().controlSize(.small)
                    Text("Importing Chrome cookies…")
                case .imported(let report):
                    let warning = report.matched == 0 || report.skipped > 0 || report.outcome != .complete
                    Image(systemName: warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(warning ? ClaudeTheme.statusWarning : ClaudeTheme.statusSuccess)
                    summary(report)
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ClaudeTheme.statusWarning)
                    Text(message)
                }
                if status != .importing {
                    Button { browser.cookieImportStatus = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: .rect(cornerRadius: 14))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(12)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityIdentifier("chrome-cookie-status")
        }
    }

    @ViewBuilder
    private func summary(_ report: ChromeCookieImportReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if report.matched == 0 {
                Text("No cookies matched this profile and site selection.").fontWeight(.medium)
            } else {
                Group {
                    if report.isWebKit {
                        Text("Verified \(report.verified) in WebKit · Skipped \(report.skipped)")
                    } else {
                        Text("Sent \(report.converted) to Chrome · Skipped \(report.skipped)")
                    }
                }
                .fontWeight(.medium)
                Text("Matched \(report.matched) · Readable \(report.readable) · Converted \(report.converted)")
                    .foregroundStyle(.secondary)
                if report.expired > 0 || report.unreadable > 0 || report.unsupported > 0 {
                    Text("Expired \(report.expired) · Unreadable \(report.unreadable) · Unsupported \(report.unsupported)")
                }
                if report.isWebKit && report.converted > report.verified {
                    Text("WebKit could not verify \(report.converted - report.verified) cookies with their original attributes.")
                }
                switch report.outcome {
                case .siteDenied(let code):
                    Text("The site denied access (HTTP \(code)). Sign in again.")
                case .reloadFailed:
                    Text("The site could not reload. Try refreshing the page.")
                case .pageChanged:
                    Text("The destination page changed. Reload it to use the imported cookies.")
                case .complete:
                    Text("Some sites require a new sign-in even after import.")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
