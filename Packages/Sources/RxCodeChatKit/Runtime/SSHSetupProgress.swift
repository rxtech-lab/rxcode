#if os(macOS)
    import Foundation
    import Observation

    /// One instance per SSH operation, so callbacks cannot update a later retry.
    @MainActor @Observable
    final class SSHSetupProgress {
        enum Operation {
            case setup, inspect, update, deploy, keepRunning

            var title: String {
                switch self {
                case .setup: "Setting up Flowcy"
                case .inspect: "Checking your server"
                case .update: "Updating Flowcy"
                case .deploy: "Deploying local build"
                case .keepRunning: "Configuring startup"
                }
            }

            var canCancel: Bool { true }
        }

        enum Stage: String {
            case connecting = "Connecting over SSH…"
            case checking = "Checking the Linux server…"
            case manifest = "Checking the signed release…"
            case downloading = "Downloading the runtime…"
            case verifying = "Verifying the runtime archive…"
            case uploading = "Uploading to the server…"
            case unpacking = "Verifying and unpacking files…"
            case installing = "Installing the runtime service…"
            case starting = "Starting the runtime service…"
            case lingering = "Keeping Flowcy running after logout…"
            case pairing = "Pairing this Mac…"
            case testing = "Checking the encrypted connection…"
            case tools = "Checking developer tools…"

            // Transfers have measurable intermediate progress. Other milestones
            // only advance when the installer reaches the next stage.
            var weight: Double { self == .downloading || self == .uploading ? 4 : 1 }
        }

        struct Transfer {
            let bytes: Int
            let total: Int
            let started: TimeInterval

            var fraction: Double { Double(bytes) / Double(total) }
            var speed: Int? {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                guard elapsed > 0.25, bytes > 0 else { return nil }
                return Int(Double(bytes) / elapsed)
            }
        }

        let operation: Operation
        let localVersion: String?
        private let stages: [Stage]
        private var index = 0
        private(set) var transfer: Transfer?
        var signInMessage: String?
        var cancelling = false

        init(_ operation: Operation, checkTools: Bool = false, localVersion: String? = nil) {
            self.operation = operation
            self.localVersion = localVersion
            let check: [Stage] = [.connecting, .checking]
            let release: [Stage] = [.manifest, .downloading]
            let install: [Stage] = [.verifying, .uploading, .unpacking, .installing, .starting, .lingering]
            let tools: [Stage] = checkTools ? [.tools] : []
            switch operation {
            case .setup: stages = check + release + install + [.pairing, .testing] + tools
            case .inspect: stages = check + tools
            case .update: stages = release + install + [.testing]
            case .deploy: stages = install + [.testing]
            case .keepRunning: stages = [.lingering, .starting]
            }
        }

        var stage: Stage { stages[index] }
        var message: String {
            if cancelling { return "Cancelling…" }
            if stage == .uploading, let transfer, transfer.bytes >= transfer.total {
                return "Finishing upload…"
            }
            return stage == .connecting ? signInMessage ?? stage.rawValue : stage.rawValue
        }

        var fraction: Double {
            let completed = stages.prefix(index).reduce(0.0) { $0 + $1.weight }
            let partial = (transfer?.fraction ?? 0) * stage.weight
            return (completed + partial) / stages.reduce(0.0) { $0 + $1.weight }
        }

        func advance(to stage: Stage) {
            // Reusing an existing installation skips the archive stages.
            guard !cancelling, let next = stages.firstIndex(of: stage), next > index else { return }
            index = next
            transfer = nil
        }

        func report(_ stage: Stage, bytes: Int, total: Int) {
            guard !cancelling, total > 0 else { return }
            advance(to: stage)
            guard self.stage == stage, bytes >= (transfer?.bytes ?? 0) else { return }
            transfer = Transfer(
                bytes: min(bytes, total), total: total,
                started: transfer?.started ?? ProcessInfo.processInfo.systemUptime)
        }

        var installHandler: @Sendable (SSHInstallProgress) -> Void {
            { [weak self] event in
                Task { @MainActor in
                    switch event {
                    case .uploading(let sent, let total): self?.report(.uploading, bytes: sent, total: total)
                    case .unpacking: self?.advance(to: .unpacking)
                    case .installing: self?.advance(to: .installing)
                    case .starting: self?.advance(to: .starting)
                    }
                }
            }
        }
    }
#endif
