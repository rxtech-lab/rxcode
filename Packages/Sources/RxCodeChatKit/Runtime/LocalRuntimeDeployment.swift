#if os(macOS)
    import RuntimeProtocol
    import SwiftUI
    import UniformTypeIdentifiers

    /// The server details come from the authenticated SSH session, even if the relay is offline.
    struct LocalRuntimeDeployment: View {
        let address: String
        let server: RuntimeSSHSetup.ServerInfo
        var isRunning = false
        let deploy: (LocalRuntimeArchive) -> Void
        @State var archive: LocalRuntimeArchive?
        @State private var choosing = false
        @State private var reading: URL?
        @State private var error: String?
        @State private var confirming = false

        var body: some View {
            Form {
                Section("Destination") {
                    LabeledContent("SSH server", value: address)
                    LabeledContent("Processor", value: server.architecture)
                    if let version = server.version {
                        LabeledContent("Installed version", value: version)
                    }
                }
                Section {
                    RuntimeRow(symbol: "doc.zipper", title: "Runtime archive", detail: archive?.filename) {
                        Button(archive == nil ? "Choose File…" : "Change…") { choosing = true }
                            .accessibilityIdentifier("runtime-choose-archive")
                    }
                    if let archive {
                        LabeledContent("Build", value: archive.version)
                        LabeledContent("Size") {
                            Text(Int64(archive.data.count), format: .byteCount(style: .file))
                        }
                        LabeledContent("SHA-256") {
                            Text(verbatim: archive.digest).font(.caption.monospaced())
                                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                                .help(archive.digest)
                        }
                    }
                } header: {
                    Text("Local Build")
                } footer: {
                    if archive == nil {
                        Text("Run this command in the Flowcy repository, then choose the .tar.gz file from Runtime/dist.")
                        Text(verbatim: "make linux-runtime ARCH=\(server.architecture)")
                            .font(.callout.monospaced()).textSelection(.enabled)
                    } else {
                        Label("This build is unsigned. Only deploy code you trust to run on the server.",
                              systemImage: "exclamationmark.triangle")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                if !isRunning {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Deploy…") { confirming = true }
                            .disabled(archive == nil || reading != nil)
                            .accessibilityIdentifier("runtime-deploy-archive")
                    }
                }
            }
            .disabled(reading != nil)
            .overlay {
                if reading != nil {
                    ProgressView("Checking the runtime archive…").padding(20)
                        .glassEffect(.regular, in: .rect(cornerRadius: 20))
                }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.archive]) { result in
                do {
                    archive = nil
                    reading = try result.get()
                } catch { self.error = error.localizedDescription }
            }
            .task(id: reading) {
                guard let reading else { return }
                defer { self.reading = nil }
                do {
                    let build = try await LocalRuntimeArchive.read(reading)
                    try Task.checkCancellation()
                    try build.validate(for: server.architecture)
                    archive = build
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
            .alert("Can’t use this archive", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } })
            ) {
                Button("Choose Another File…") { choosing = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
            .confirmationDialog(
                "Deploy to \(address)?", isPresented: $confirming, titleVisibility: .visible, presenting: archive
            ) { build in
                Button("Deploy and Restart", role: .destructive) { deploy(build) }
            } message: { build in
                Text("The server will run unsigned build \(build.version) as your SSH user. Flowcy will restart the runtime if it’s idle.")
            }
        }
    }
#endif
