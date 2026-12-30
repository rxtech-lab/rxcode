import Foundation
import RxCodeCore

/// The studio's build as a short list of steps. The agent transcript stays in its own log.
struct AvatarBuildActivity: Equatable {
    enum Kind: String {
        case design, approval, inspection, layers, assembly, cloudRig, motions, animation

        var title: String {
            switch self {
            case .design: "Design front view"
            case .approval: "Your approval"
            case .inspection: "Inspect portrait"
            case .layers: "Draw layers"
            case .assembly: "Review blink and speech"
            case .cloudRig: "Separate layers and rig in Flowcy Cloud"
            case .motions: "Check model and motions"
            case .animation: "Draw and animate poses"
            }
        }
    }

    enum State: Equatable {
        case pending, running, waiting, done, stopped
        case failed(String)
    }

    struct Step: Identifiable, Equatable {
        let kind: Kind
        var state = State.pending
        var started: Date?
        var finished: Date?
        var id: Kind { kind }

        var duration: Duration? {
            guard let started, let finished else { return nil }
            return .seconds(finished.timeIntervalSince(started))
        }
    }

    private(set) var steps: [Step]
    private(set) var savedLayers: Set<String> = []
    private(set) var activeLayers: Set<String> = []

    init(_ kinds: [Kind] = []) { steps = kinds.map { Step(kind: $0) } }

    var isRunning: Bool { steps.contains { $0.state == .running } }
    var completed: Int { steps.count { $0.state == .done } }
    /// The step the user should look at now.
    var current: Step? { steps.first { $0.state != .done } }

    /// Replaces the upcoming steps and keeps what already finished.
    mutating func plan(_ kinds: [Kind]) {
        let finished = steps.filter { ($0.kind == .design || $0.kind == .approval) && $0.state != .pending }
        steps = kinds.map { kind in finished.first { $0.kind == kind } ?? Step(kind: kind) }
        activeLayers = []
    }

    mutating func start(_ kind: Kind, at date: Date = .now) {
        guard let index = steps.firstIndex(where: { $0.kind == kind }) else { return }
        for i in steps.indices {
            if i < index, steps[i].state != .done {
                steps[i].state = .done
                // Skipped steps never ran and have no duration.
                if steps[i].started != nil { steps[i].finished = date }
            } else if i > index {
                steps[i] = Step(kind: steps[i].kind)
            }
        }
        guard steps[index].state != .running else { return }
        steps[index].state = .running
        // A repair returns to an earlier step and keeps its original start.
        steps[index].started = steps[index].started ?? date
        steps[index].finished = nil
    }

    /// The build pauses until the user acts, so no time is counted.
    mutating func `await`(_ kind: Kind) {
        start(kind)
        guard let index = steps.firstIndex(where: { $0.kind == kind }) else { return }
        steps[index].state = .waiting
        steps[index].started = nil
    }

    mutating func update(_ progress: Live2DRefinement.Progress) {
        savedLayers = progress.saved
        activeLayers = []
        switch progress.stage {
        case .inspecting: start(.inspection)
        case .drawing(let layer), .checking(let layer):
            start(.layers)
            activeLayers = [layer]
        case .saved: start(.layers)
        case .repairing(let layers):
            start(.layers)
            activeLayers = Set(layers)
        case .reviewing: start(.assembly)
        }
    }

    mutating func finish() {
        activeLayers = []
        for i in steps.indices where steps[i].state != .done {
            steps[i].state = .done
            if steps[i].started != nil { steps[i].finished = .now }
        }
    }

    mutating func fail(_ message: String) { end(.failed(message)) }
    mutating func stop() { end(.stopped) }

    private mutating func end(_ state: State) {
        activeLayers = []
        for i in steps.indices where steps[i].state == .running {
            steps[i].state = state
            steps[i].finished = .now
        }
    }
}
