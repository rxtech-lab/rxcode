import Foundation
import JSONSchemaValidator
import RxCodeCore

extension AppState {
    func handleContainerTool(_ tool: IDEContainerTool, arguments: JSONValue, sessionKey: String,
                             tools: IDEContainerTools = .shared) async throws -> JSONValue {
        func activeTurn() throws -> UUID {
            try checkToolRole(tool.rawValue, sessionKey: sessionKey)
            guard let state = sessionStates[resolveCurrentSessionId(sessionKey)],
                  state.isStreaming, !state.planMode, state.permissionMode != .plan,
                  let id = state.activeStreamId else {
                throw IDEToolError.notSupported("Changes require an active turn outside Plan mode.")
            }
            return id
        }
        let turn = tool.readOnly ? nil : try activeTurn()
        let result = try await tools.call(tool, arguments: arguments) { request in
            guard let turn, try activeTurn() == turn else { throw CancellationError() }
            guard await self.requestAgentConfirmation(request, sessionKey: sessionKey) else { return false }
            guard try activeTurn() == turn else { throw CancellationError() }
            return true
        }
        return jsonTextResult(result)
    }
}

/// Use the same typed operations and stale-selection checks as the windows.
/// Only return projected metadata. Raw descriptions, logs, environment variables,
/// mount paths, chart values and registry credentials stay out of chat.
struct IDEContainerTools {
    static let shared = IDEContainerTools()
    var kube: any KubernetesClient = Kubectl()
    var helm = Helm()
    var docker = DockerCLI()
    var lifecycle: any ContainerLifecycle = AppleContainerLifecycle()
    var registry: any ContainerRegistry = OnlineContainerRegistry()

    typealias Confirm = @MainActor (ConfirmationTool.Request) async throws -> Bool

    func call(_ tool: IDEContainerTool, arguments: JSONValue, confirm: Confirm) async throws -> JSONValue {
        guard let input = arguments.objectValue, let schema = tool.descriptor.inputSchema.objectValue else {
            throw IDEToolError.invalidArguments("Pass a JSON object.")
        }
        do {
            try JSONSchemaValidator.validate(input.mapValues(\.foundationObject), schema: schema.mapValues(\.foundationObject))
        } catch {
            throw IDEToolError.invalidArguments("Check the required fields and supported values for \(tool.rawValue).")
        }
        for (key, value) in input {
            guard case .string(let text) = value else { continue }
            // The validator expects Int length bounds, but JSONValue stores them as Double.
            if let limit = schema["properties"]?[key]?["maxLength"]?.numberValue,
               Double(text.unicodeScalars.count) > limit {
                throw IDEToolError.invalidArguments("Value for \(key) exceeds the allowed length.")
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 2048,
                  text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                throw IDEToolError.invalidArguments("Use nonempty, single-line values without control characters.")
            }
        }
        try Task.checkCancellation()
        let page = arguments["page"]?.numberValue.flatMap(Int.init(exactly:)) ?? 1
        guard (1...100_000).contains(page) else { throw IDEToolError.invalidArguments("Invalid page.") }
        let namespace = arguments["namespace"]?.stringValue
        if let namespace, !Helm.validNamespace(namespace) {
            throw IDEToolError.invalidArguments("Invalid Kubernetes namespace.")
        }
        do {
            switch tool {
            case .contexts:
                let config = try await kube.config()
                return ["current": config.current.map(JSONValue.string) ?? .null,
                        "contexts": .array(config.contexts.map(JSONValue.string)),
                        "kinds": .array(Self.kinds.map { .string($0.rawValue) })]
            case .metrics:
                return try await metrics(arguments, namespace: namespace)
            case .resources, .workload:
                return try await kubernetes(tool, arguments, namespace: namespace, page: page, confirm: confirm)
            case .helmList, .helmInstall:
                return try await charts(tool, arguments, namespace: namespace, page: page, confirm: confirm)
            case .dockerContexts:
                let contexts = try await docker.contexts()
                return ["current": .string(contexts.current), "contexts": .array(contexts.names.map(JSONValue.string))]
            case .inventory, .container:
                let resource = arguments["resource"]?.stringValue
                if arguments["runtime"] == "docker" {
                    guard let context = arguments["context"]?.stringValue else {
                        throw IDEToolError.invalidArguments("Pass the Docker CLI context from ide__docker_contexts.")
                    }
                    if tool == .inventory { return try await dockerInventory(resource, context: context, page: page) }
                    return try await dockerAction(arguments, context: context, confirm: confirm)
                }
                guard arguments["runtime"] == "apple", arguments["context"] == nil else {
                    throw IDEToolError.invalidArguments("Use runtime apple without a context or docker with a context.")
                }
                if tool == .inventory { return try await inventory(resource, page: page) }
                return try await container(arguments, confirm: confirm)
            case .search:
                let result = try await registry.browse(query: arguments["query"]?.stringValue ?? "", page: page)
                return ["more": .bool(result.more), "items": .array(result.items.map {
                    ["repository": .string($0.reference.repository), "pulls": .number(Double($0.pulls)),
                     "stars": .number(Double($0.stars))]
                })]
            }
        } catch let error as IDEToolError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ContainerServiceError {
            throw IDEToolError.handlerFailed(error.message)
        } catch {
            // Subprocess and decoding errors can include sensitive input.
            throw IDEToolError.handlerFailed("Could not complete \(tool.rawValue). Check the runtime, target and access in RxCode before retrying.")
        }
    }

    private func results<T>(_ items: [T], page: Int, project: (T) -> JSONValue) -> JSONValue {
        let offset = (page - 1) * 50
        return ["page": .number(Double(page)), "more": .bool(items.count > offset + 50),
                "items": .array(items.dropFirst(offset).prefix(50).map(project))]
    }

    private static var kinds: [KubeKind] {
        KubeKind.allCases.filter { $0 != .secrets }
    }

    private func context(_ arguments: JSONValue, active: Bool) async throws -> String {
        guard let name = arguments["context"]?.stringValue else {
            throw IDEToolError.invalidArguments("Pass a Kubernetes context.")
        }
        let config = try await kube.config()
        guard config.contexts.contains(name), !active || config.current == name else {
            throw IDEToolError.invalidArguments("Check ide__kubernetes_contexts. Changes require the current context.")
        }
        return name
    }

    private func metrics(_ args: JSONValue, namespace: String?) async throws -> JSONValue {
        let context = try await context(args, active: false)
        var target: KubeResource?
        if args["kind"] != nil || args["name"] != nil || namespace != nil {
            guard let kind = Self.kinds.first(where: { $0.rawValue == args["kind"]?.stringValue }),
                  kind.isNamespaced == (namespace != nil), let name = args["name"]?.stringValue else {
                throw IDEToolError.invalidArguments("For per-resource metrics pass kind, name and namespace (except for nodes).")
            }
            let items = try await kube.list(kind, context: context, namespace: namespace)
            guard let item = items.first(where: { $0.name == name && $0.namespace == namespace }), item.hasMetrics else {
                throw IDEToolError.invalidArguments("Check the resource name and whether it supports metrics.")
            }
            target = item
        }
        let sample = try await kube.metrics(context: context, resource: target)
        return ["time": .string(sample.time.ISO8601Format()), "cpu_cores": .number(sample.cpu), "memory_bytes": .number(sample.memory)]
    }

    private func kubernetes(_ tool: IDEContainerTool, _ args: JSONValue, namespace: String?,
                            page: Int, confirm: Confirm) async throws -> JSONValue {
        guard let kind = Self.kinds.first(where: { $0.rawValue == args["kind"]?.stringValue }),
              kind.isNamespaced || namespace == nil else {
            throw IDEToolError.invalidArguments("Check the kind and namespace. See ide__kubernetes_contexts.")
        }
        let context = try await context(args, active: !tool.readOnly)
        let name = args["name"]?.stringValue
        let items = try await kube.list(kind, context: context, namespace: namespace)
        if tool == .resources {
            return results(items.filter { name == nil || $0.name == name }, page: page) { item in
                var row: [String: JSONValue] = ["uid": .string(item.id), "name": .string(item.name),
                                                "status": .string(item.status), "health": .string(item.health.rawValue)]
                row["namespace"] = item.namespace.map(JSONValue.string)
                row["ready"] = item.ready.map(JSONValue.string)
                row["restarts"] = item.restarts.map { .number(Double($0)) }
                row["replicas"] = item.replicas.map { .number(Double($0)) }
                row["created_at"] = item.createdAt.map { .string($0.ISO8601Format()) }
                return .object(row)
            }
        }

        guard let namespace, let name,
              let item = items.first(where: { $0.name == name && $0.namespace == namespace && $0.id == args["uid"]?.stringValue }),
              let verb = args["action"]?.stringValue, verb == "scale" || args["replicas"] == nil else {
            throw IDEToolError.invalidArguments("Use the exact target from ide__kubernetes_list and pass replicas only for scale.")
        }
        let action: KubeAction
        var message = "Context: \(context)\nNamespace: \(namespace)\nResource: \(kind.rawValue)/\(name)"
        switch (verb, kind) {
        case ("scale", .deployments), ("scale", .statefulsets):
            guard let count = args["replicas"]?.numberValue.flatMap(Int32.init(exactly:)), count >= 0,
                  let current = item.replicas, Int(count) != current else {
                throw IDEToolError.invalidArguments("Choose a different, nonnegative integer replica count.")
            }
            action = .scale(Int(count))
            message += "\nReplicas: \(current) → \(count)"
        case ("restart", .deployments), ("restart", .statefulsets), ("restart", .daemonsets):
            action = .restart
        case ("delete", .pods), ("delete", .deployments):
            action = .delete
        default:
            throw IDEToolError.invalidArguments("Unsupported action for this workload kind.")
        }
        guard try await confirm(.init(title: "\(verb.capitalized) Kubernetes workload?", message: message,
                                      confirmLabel: verb.capitalized, isDestructive: action == .delete || action == .scale(0)))
        else { return ["status": "cancelled"] }
        try Task.checkCancellation()
        try await kube.perform(action, on: item, context: context)
        return ["status": "submitted", "uid": .string(item.id)]
    }

    private func charts(_ tool: IDEContainerTool, _ args: JSONValue, namespace: String?,
                        page: Int, confirm: Confirm) async throws -> JSONValue {
        if tool == .helmInstall {
            let context = try await context(args, active: true)
            guard let namespace, let release = args["release"]?.stringValue, Helm.validRelease(release),
                  let chart = try await helm.charts().first(where: {
                      $0.name == args["chart"]?.stringValue && $0.version == args["version"]?.stringValue && $0.isInstallable
                  }) else {
                throw IDEToolError.invalidArguments("Use an available chart version and a valid release name.")
            }
            let repository = try await helm.repository(for: chart)
            let message = "Context: \(context)\nNamespace: \(namespace)\nRelease: \(release)\nChart: \(chart.name) \(chart.version)\nUses the chart’s default values."
            guard try await confirm(.init(title: "Install Helm chart?", message: message, confirmLabel: "Install"))
            else { return ["status": "cancelled"] }
            try Task.checkCancellation()
            try await helm.install(chart: chart, release: release, context: context, namespace: namespace, repository: repository)
            return ["status": "installed", "release": .string(release)]
        }
        switch args["resource"]?.stringValue {
        case "releases":
            let context = try await context(args, active: false)
            return results(try await helm.releases(context: context, namespace: namespace), page: page) {
                ["name": .string($0.name), "namespace": .string($0.namespace), "chart": .string($0.chart), "status": .string($0.status)]
            }
        case "charts" where namespace == nil && args["context"] == nil:
            return results(try await helm.charts(), page: page) { ["chart": .string($0.name), "version": .string($0.version)] }
        case "plugins" where namespace == nil && args["context"] == nil:
            return results(try await helm.plugins(), page: page) { ["name": .string($0.name), "version": .string($0.version)] }
        case "repositories" where namespace == nil && args["context"] == nil:
            return results(try await helm.repositories(), page: page) { ["name": .string($0.name)] }
        default:
            throw IDEToolError.invalidArguments("Pass a context and optional namespace only for releases.")
        }
    }

    private func dockerInventory(_ resource: String?, context: String, page: Int) async throws -> JSONValue {
        guard try await docker.contexts().names.contains(context) else {
            throw IDEToolError.invalidArguments("Use a configured context from ide__docker_contexts.")
        }
        switch resource {
        case "stats":
            return results(try await docker.stats(context: context), page: page) {
                ["id": .string($0.id), "cpu": .string($0.cpu), "memory": .string($0.memory),
                 "network_io": .string($0.network), "disk_io": .string($0.disk)]
            }
        case "containers":
            return results(try await docker.containers(context: context), page: page) {
                ["id": .string($0.id), "name": .string($0.name), "state": .string($0.state),
                 "image": .string($0.image), "ports": .string($0.ports)]
            }
        case "images":
            return results(try await docker.images(context: context), page: page) {
                ["id": .string($0.id), "repository": .string($0.repository), "tag": .string($0.tag), "digest": .string($0.digest)]
            }
        case "volumes":
            return results(try await docker.volumes(context: context), page: page) {
                ["name": .string($0.name), "driver": .string($0.driver)]
            }
        default:
            throw IDEToolError.invalidArguments("Choose containers, images, volumes or stats.")
        }
    }

    private func dockerAction(_ args: JSONValue, context: String, confirm: Confirm) async throws -> JSONValue {
        guard let verb = args["action"]?.stringValue, let action = DockerCLI.Action(rawValue: verb),
              let target = args["target"]?.stringValue else { throw IDEToolError.invalidArguments("Pass action and target.") }
        let change = try await docker.prepare(action, target: target, context: context)
        var message = "Docker context: \(context)\nTarget: \(change.target)"
        if let item = change.container { message += "\nContainer: \(item.name)\nImage: \(item.image)" }
        let title = action == .pull ? "Pull Docker image?" : "\(verb.capitalized) Docker container?"
        guard try await confirm(.init(title: title, message: message, confirmLabel: verb.capitalized, isDestructive: action == .delete))
        else { return ["status": "cancelled"] }
        try Task.checkCancellation()
        try await docker.perform(change)
        return ["status": "completed", "target": .string(change.target), "context": .string(context)]
    }

    private func inventory(_ resource: String?, page: Int) async throws -> JSONValue {
        if resource == "stats" {
            return results(try await lifecycle.samples(), page: page) {
                ["id": .string($0.id), "cpu": .string($0.cpu), "memory_bytes": .number(Double($0.memoryUsageBytes)),
                 "memory_limit_bytes": .number(Double($0.memoryLimitBytes)), "processes": .number(Double($0.numProcesses))]
            }
        }
        let snapshot = try await lifecycle.inventory()
        switch resource {
        case "containers":
            return results(snapshot.containers, page: page) {
                ["id": .string($0.id), "state": .string($0.state), "image": .string($0.reference.id),
                 "digest": .string($0.digest), "ports": .array($0.publishedPorts.map(JSONValue.string))]
            }
        case "images":
            return results(snapshot.images, page: page) {
                ["id": .string($0.id), "digest": .string($0.digest), "platforms": .array($0.platforms.map(JSONValue.string))]
            }
        case "volumes":
            guard snapshot.volumeError == nil else { throw IDEToolError.handlerFailed("Volume inventory is unavailable.") }
            return results(snapshot.volumes, page: page) { ["name": .string($0.name)] }
        default:
            throw IDEToolError.invalidArguments("Choose containers, images, volumes or stats.")
        }
    }

    private func container(_ args: JSONValue, confirm: Confirm) async throws -> JSONValue {
        guard let verb = args["action"]?.stringValue, let target = args["target"]?.stringValue else {
            throw IDEToolError.invalidArguments("Pass action and target.")
        }
        let action: ContainerAction
        let message: String
        if verb == "pull" {
            guard let image = ContainerImageReference(target), image.host == "docker.io" else {
                throw IDEToolError.invalidArguments("Pass a Docker Hub image reference.")
            }
            action = .pull(image)
            message = "Pull \(image.id) into Apple container using its saved Docker Hub login."
        } else {
            guard AppleContainerLifecycle.validIdentifier(target),
                  let item = try await lifecycle.inventory().containers.first(where: { $0.id == target }) else {
                throw IDEToolError.invalidArguments("Choose a container ID from ide__docker_inventory.")
            }
            switch (verb, item.state) {
            case ("start", "stopped"): action = .start(item)
            case ("stop", "running"): action = .stop(item)
            case ("restart", "running"): action = .restart(item)
            case ("delete", "stopped"): action = .delete(item)
            default: throw IDEToolError.invalidArguments("Action unavailable in the container’s current state.")
            }
            message = "Runtime: Apple container\nContainer: \(item.id)\nImage: \(item.reference.id)"
        }
        guard try await confirm(.init(title: "\(action.title)?", message: message,
                                      confirmLabel: verb.capitalized, isDestructive: verb == "delete"))
        else { return ["status": "cancelled"] }
        try Task.checkCancellation()
        try await lifecycle.perform(action)
        return ["status": "completed", "target": .string(target)]
    }
}
