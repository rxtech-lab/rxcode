import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Whether agents on one runtime work in Docker containers, and in which image.
struct RuntimeIsolationView: View {
    @Environment(\.canRepairRuntime) private var canRepair
    let machine: ExecutionMachine
    private let directory = RuntimeDirectory.shared
    @State private var repair: RuntimeRepairTarget?
    @State private var activity: LocalizedStringKey?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0
    @State private var error: String?

    var body: some View {
        Group {
            if let isolation = directory.statuses[machine.id]?.isolation {
                RuntimeIsolationContent(
                    machine: machine.name, isolation: isolation,
                    setUp: canRepair ? { repair = .init(machine: machine, failure: nil) } : nil,
                    check: { Task { await check() } },
                    save: save)
            } else {
                ContentUnavailableView(
                    "Update the runtime", systemImage: "shippingbox",
                    description: Text("This version of the runtime on \(machine.name) can’t run jobs in Docker."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Job Isolation")
        .disabled(activity != nil)
        .runtimeFeedback(activity: activity, notice: $notice, successes: successes)
        .runtimeRepair($repair)
        .onChange(of: repair == nil) { _, closed in if closed { Task { await check() } } }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert(
            "Job isolation on \(machine.name)",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .task {
            // The runtime checks Docker after it replies, so ask until the result is in.
            for _ in 0..<5 where directory.statuses[machine.id]?.isolation?.docker == nil {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                try? await directory.refresh(machine)
            }
        }
    }

    private func save(_ enabled: Bool, _ image: String) {
        activity = "Updating \(machine.name)…"
        notice = nil
        Task {
            defer { activity = nil }
            do {
                _ = try await directory.request(.isolate(enabled, image: image), on: machine)
                try await directory.refresh(machine)
                notice = "Applies to new jobs"
                successes += 1
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    /// The first reply starts a new check. The second one has its result.
    private func check() async {
        activity = "Checking Docker…"
        defer { activity = nil }
        do {
            try await directory.refresh(machine)
            try await Task.sleep(for: .seconds(2))
            try await directory.refresh(machine)
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

/// Plain values, so it renders without a connection.
struct RuntimeIsolationContent: View {
    let machine: String
    let isolation: RuntimeIsolation
    var setUp: (() -> Void)?
    var check: () -> Void = {}
    var save: (_ enabled: Bool, _ image: String) -> Void = { _, _ in }
    @State private var confirmingOff = false
    @State private var editingImage = false

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Run jobs in Docker",
                    isOn: Binding(
                        get: { isolation.enabled },
                        set: { enabled in
                            if enabled { save(true, isolation.image) } else { confirmingOff = true }
                        }))
                    .confirmationDialog(
                        "Run jobs directly on \(machine)?", isPresented: $confirmingOff, titleVisibility: .visible
                    ) {
                        Button("Turn Off Isolation", role: .destructive) { save(false, isolation.image) }
                    } message: {
                        Text("Agents will be able to use every file and program of the Linux account.")
                    }
            } footer: {
                Text("Each job gets its own container with the project, the coding agent and its sign-in. Other projects and files on the server stay out of reach. Containers can use the network.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                RuntimeRow(symbol: "shippingbox", title: "Docker", detail: detail) {
                    Button("Check Again", action: check).runtimeGlassButton()
                }
                if isolation.blocksJobs, let setUp {
                    RuntimeRow(
                        symbol: "wrench.and.screwdriver", title: "Set Up Docker",
                        detail: String(localized: "Opens the repair options for this server", bundle: .module)
                    ) {
                        Button("Set Up…", action: setUp).runtimeGlassButton()
                    }
                }
                RuntimeRow(symbol: "square.stack.3d.up", title: "Image", detail: isolation.image) {
                    Button("Change…") { editingImage = true }.runtimeGlassButton()
                }
                .disabled(!isolation.enabled)
            }
        }
        .formStyle(.grouped)
        .sensoryFeedback(.selection, trigger: isolation.enabled)
        .sheet(isPresented: $editingImage) {
            RuntimeImageSheet(image: isolation.image) { save(isolation.enabled, $0) }
        }
    }

    private var detail: String {
        switch isolation.docker {
        case .ready: String(localized: "Ready", bundle: .module)
        case .missing: String(localized: "Not installed. New jobs won’t start while isolation is on.", bundle: .module)
        case .unreachable:
            String(localized: "Not running, or closed to this Linux user. New jobs won’t start while isolation is on.", bundle: .module)
        case nil: String(localized: "Checking…", bundle: .module)
        }
    }
}

struct RuntimeImageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name: String
    let image: String
    let save: (String) -> Void

    init(image: String, save: @escaping (String) -> Void) {
        self.image = image
        self.save = save
        _name = State(initialValue: image)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { RuntimeIsolation.isValid(image: trimmed) && trimmed != image }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Image", text: $name)
                        .focused($focused)
                        .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit(submit)
                    Button("Use Default Image") { name = RuntimeIsolation.defaultImage }
                        .disabled(trimmed == RuntimeIsolation.defaultImage)
                } footer: {
                    Text("Choose an image with the tools your projects need. It must include Git and Node.js, and can’t be based on Alpine Linux. The next job downloads it.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Docker Image")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: submit).disabled(!canSave)
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 420, idealWidth: 460, minHeight: 250, idealHeight: 270, maxHeight: .infinity)
        #else
            .presentationDetents([.medium, .large])
        #endif
        .onAppear { focused = true }
    }

    private func submit() {
        guard canSave else { return }
        save(trimmed)
        dismiss()
    }
}

#if DEBUG
    #Preview("Job isolation, Docker missing") {
        NavigationStack {
            RuntimeIsolationContent(machine: "home-server", isolation: .init(docker: .missing), setUp: {})
                .navigationTitle("Job Isolation")
        }
        .runtimeSize()
    }
#endif
