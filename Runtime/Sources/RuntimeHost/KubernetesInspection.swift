import Foundation
import RuntimeProtocol

/// Allowlisted Kubernetes and Helm inspection on the runtime host.
/// Never surfaces secret values, kubeconfig credentials, or raw credential-helper diagnostics.
enum KubernetesInspection {
    private static let allowedKinds: Set<String> = [
        "nodes", "namespaces", "events",
        "pods", "deployments", "statefulsets", "daemonsets", "replicasets", "replicationcontrollers", "jobs", "cronjobs",
        "configmaps", "secrets", "resourcequotas", "limitranges", "poddisruptionbudgets", "priorityclasses", "runtimeclasses", "leases",
        "mutatingwebhookconfigurations", "validatingwebhookconfigurations", "validatingadmissionpolicies", "validatingadmissionpolicybindings",
        "horizontalpodautoscalers", "verticalpodautoscalers",
        "services", "endpointslices", "endpoints", "ingresses", "ingressclasses", "networkpolicies",
        "gateways.gateway.networking.k8s.io", "gatewayclasses.gateway.networking.k8s.io",
        "httproutes.gateway.networking.k8s.io", "grpcroutes.gateway.networking.k8s.io", "referencegrants.gateway.networking.k8s.io",
        "persistentvolumeclaims", "persistentvolumes", "storageclasses", "csidrivers", "csinodes", "volumeattachments",
        "deviceclasses", "resourceslices", "resourceclaims", "resourceclaimtemplates",
        "serviceaccounts", "roles", "rolebindings", "clusterroles", "clusterrolebindings", "customresourcedefinitions",
    ]

    private static let metadataOnlyKinds: Set<String> = [
        "configmaps", "secrets", "resourcequotas", "limitranges", "poddisruptionbudgets", "priorityclasses", "runtimeclasses", "leases",
        "mutatingwebhookconfigurations", "validatingwebhookconfigurations", "validatingadmissionpolicies", "validatingadmissionpolicybindings",
        "horizontalpodautoscalers", "verticalpodautoscalers",
        "endpointslices", "endpoints", "ingressclasses", "networkpolicies",
        "gateways.gateway.networking.k8s.io", "gatewayclasses.gateway.networking.k8s.io",
        "httproutes.gateway.networking.k8s.io", "grpcroutes.gateway.networking.k8s.io", "referencegrants.gateway.networking.k8s.io",
        "storageclasses", "csidrivers", "csinodes", "volumeattachments",
        "deviceclasses", "resourceslices", "resourceclaims", "resourceclaimtemplates",
        "serviceaccounts", "roles", "rolebindings", "clusterroles", "clusterrolebindings", "customresourcedefinitions",
    ]

    static func execute(_ command: RuntimeKubernetesCommand, providerDirectory: URL?) async throws -> RuntimeKubernetesReply {
        switch command {
        case .helm(let helmCommand):
            return try await executeHelm(helmCommand, providerDirectory: providerDirectory)
        default:
            guard let kubectl = InfrastructureProcess.resolve("kubectl", providerDirectory: providerDirectory) else {
                throw RuntimeFailure("kubectl isn't installed on this runtime.")
            }
            return try await executeKubectl(command, kubectl: kubectl)
        }
    }

    private static func executeKubectl(_ command: RuntimeKubernetesCommand, kubectl: URL) async throws -> RuntimeKubernetesReply {
        switch command {
        case .config:
            let (contexts, current) = try await readConfig(kubectl: kubectl)
            return RuntimeKubernetesReply(contexts: contexts, currentContext: current)

        case .useContext(let name):
            guard validContext(name) else { throw RuntimeFailure("Choose a Kubernetes context.") }
            let out = await InfrastructureProcess.run(executable: kubectl, arguments: ["config", "use-context", "--", name], timeout: 15)
            guard out.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(out)) }
            let (contexts, current) = try await readConfig(kubectl: kubectl)
            return RuntimeKubernetesReply(contexts: contexts, currentContext: current)

        case .list(let kind, let context, let namespace, let metadataOnly, let isNamespaced):
            guard allowedKinds.contains(kind) else { throw RuntimeFailure("Unsupported Kubernetes resource kind.") }
            let flags = try scope(context: context, isNamespaced: isNamespaced, namespace: namespace, allowAll: true)
            let forceMetadata = metadataOnly || metadataOnlyKinds.contains(kind) || kind == "secrets"
            let args: [String]
            if forceMetadata {
                let query = #"jsonpath={range .items[*]}{.metadata.name}{"\u0000"}{.metadata.namespace}{"\u0000"}{.metadata.uid}{"\u0000"}{.metadata.creationTimestamp}{"\u0000"}{.metadata.deletionTimestamp}{"\u0000"}{.kind}{"\u0000"}{end}"#
                args = ["get", kind, "-o", query] + flags
            } else {
                args = ["get", kind, "-o", "json"] + flags
            }
            let out = await InfrastructureProcess.run(executable: kubectl, arguments: args, timeout: 25)
            guard out.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(out)) }
            return RuntimeKubernetesReply(output: out.stdout)

        case .describe(let kind, let name, let context, let namespace):
            guard allowedKinds.contains(kind), kind != "secrets" else {
                throw RuntimeFailure("Only secret metadata is available.")
            }
            let target = try resourceTarget(kind: kind, name: name)
            let flags = try scope(context: context, isNamespaced: namespace != nil, namespace: namespace, allowAll: false)
            let out = await InfrastructureProcess.run(
                executable: kubectl,
                arguments: ["describe", target] + flags,
                timeout: 20,
                maxStdoutBytes: 262_144
            )
            guard out.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(out)) }
            return RuntimeKubernetesReply(output: out.stdout)

        case .logs(let pod, let context, let namespace, let container):
            let target = try resourceTarget(kind: "pods", name: pod)
            let flags = try scope(context: context, isNamespaced: true, namespace: namespace, allowAll: false)
            var args = ["logs", target, "--tail=200", "--limit-bytes=262144"]
            if let container {
                guard validName(container) else { throw RuntimeFailure("Choose a valid container name.") }
                args.append("--container=\(container)")
            }
            let out = await InfrastructureProcess.run(
                executable: kubectl,
                arguments: args + flags,
                timeout: 20,
                maxStdoutBytes: 262_144
            )
            guard out.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(out)) }
            return RuntimeKubernetesReply(output: out.stdout)

        case .metrics(let context, let nodes, let resourceName, let selector, let namespace):
            var args = ["top", nodes ? "nodes" : "pods", "--no-headers"]
            if let resourceName {
                guard validName(resourceName) else { throw RuntimeFailure("Invalid Kubernetes resource name.") }
                args.append(resourceName)
            } else if let selector {
                guard !selector.isEmpty, selector.utf8.count <= 1024,
                      selector.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                    throw RuntimeFailure("Invalid label selector.")
                }
                args.append("--selector=\(selector)")
            }
            let flags = try scope(context: context, isNamespaced: !nodes, namespace: namespace, allowAll: !nodes && namespace == nil)
            let out = await InfrastructureProcess.run(executable: kubectl, arguments: args + flags, timeout: 15)
            guard out.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(out)) }
            return RuntimeKubernetesReply(output: out.stdout)

        case .perform(let action, let kind, let name, let uid, let context, let namespace):
            guard allowedKinds.contains(kind), !uid.isEmpty, !uid.contains("\0") else {
                throw RuntimeFailure("Invalid Kubernetes target.")
            }
            let target = try resourceTarget(kind: kind, name: name)
            let flags = try scope(context: context, isNamespaced: namespace != nil, namespace: namespace, allowAll: false)
            let actionArgs: [String]
            switch (action, kind) {
            case (.scale(let count, let current), "deployments"), (.scale(let count, let current), "statefulsets"):
                guard (0...Int(Int32.max)).contains(count), (0...Int(Int32.max)).contains(current) else {
                    throw RuntimeFailure("Choose a valid replica count.")
                }
                actionArgs = ["scale", target, "--replicas=\(count)", "--current-replicas=\(current)"]
            case (.restart, "deployments"), (.restart, "statefulsets"), (.restart, "daemonsets"):
                actionArgs = ["rollout", "restart", target]
            case (.delete, "pods"), (.delete, "deployments"):
                actionArgs = ["delete", target, "--wait=false"]
            default:
                throw RuntimeFailure("This action is unavailable for the selected resource.")
            }

            // Re-verify active context and UID before mutating (prevents TOCTOU races).
            let (_, activeContext) = try await readConfig(kubectl: kubectl)
            guard activeContext == context else {
                throw RuntimeFailure("The active context changed. Refresh and try again.")
            }
            let uidOut = await InfrastructureProcess.run(
                executable: kubectl,
                arguments: ["get", target, "-o", "jsonpath={.metadata.uid}"] + flags,
                timeout: 15
            )
            guard uidOut.exitCode == 0,
                  uidOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == uid else {
                throw RuntimeFailure("The selected resource changed. Refresh and try again.")
            }
            let execOut = await InfrastructureProcess.run(executable: kubectl, arguments: actionArgs + flags, timeout: 25)
            guard execOut.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(execOut)) }
            return RuntimeKubernetesReply()

        case .helm:
            throw RuntimeFailure("Unexpected Helm command.")
        }
    }

    private static func readConfig(kubectl: URL) async throws -> (contexts: [String], current: String?) {
        let query = #"jsonpath={.current-context}{"\u0000"}{range .contexts[*]}{.name}{"\u0000"}{end}"#
        let out = await InfrastructureProcess.run(executable: kubectl, arguments: ["config", "view", "-o", query], timeout: 15)
        guard out.exitCode == 0 else { throw RuntimeFailure(kubectlFailure(out)) }
        guard out.stdout.last == "\0" else { throw RuntimeFailure("Could not read Kubernetes contexts.") }
        let fields = out.stdout.dropLast().split(separator: "\0", omittingEmptySubsequences: false)
        let contexts = fields.dropFirst().map(String.init)
        let current = String(fields[0])
        return (contexts, contexts.contains(current) ? current : nil)
    }

    private static func executeHelm(_ command: RuntimeHelmCommand, providerDirectory: URL?) async throws -> RuntimeKubernetesReply {
        guard let helm = InfrastructureProcess.resolve("helm", providerDirectory: providerDirectory) else {
            throw RuntimeFailure("Helm isn't installed on this runtime.")
        }
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("HELM_KUBE") { environment[key] = nil }

        let args: [String]
        let isRepoOrSearch: Bool
        switch command {
        case .releases(let context, let namespace, let offset):
            guard validContext(context), namespace.map(validNamespace) ?? true, offset >= 0 else {
                throw RuntimeFailure("Choose a Kubernetes context and a valid namespace.")
            }
            let scope = namespace.map { "--namespace=\($0)" } ?? "--all-namespaces"
            args = ["list", "--kube-context=\(context)", scope, "--max=256", "--offset=\(offset)", "-o", "json"]
            isRepoOrSearch = false
        case .charts:
            args = ["search", "repo", "-o", "json"]
            isRepoOrSearch = true
        case .versions(let chart):
            guard validChartName(chart) else { throw RuntimeFailure("Invalid chart name.") }
            args = ["search", "repo", chart, "--versions", "-o", "json"]
            isRepoOrSearch = true
        case .show(let part, let chart, let version):
            guard ["chart", "readme", "values"].contains(part), validChartName(chart), validVersion(version) else {
                throw RuntimeFailure("Invalid chart details request.")
            }
            args = ["show", part, chart, "--version=\(version)"]
            isRepoOrSearch = false
        case .repositories:
            args = ["repo", "list", "-o", "json"]
            isRepoOrSearch = true
        case .plugins:
            args = ["plugin", "list"]
            isRepoOrSearch = false
        }

        let out = await InfrastructureProcess.run(
            executable: helm,
            arguments: args,
            environment: environment,
            timeout: 25
        )
        guard out.exitCode == 0 else {
            let text = out.stderr.lowercased()
            if isRepoOrSearch && text.contains("no repositories") {
                return RuntimeKubernetesReply(output: "[]")
            }
            if text.contains("forbidden") || text.contains("unauthorized") {
                throw RuntimeFailure("Access denied. Check your Kubernetes permissions on this runtime.")
            }
            throw RuntimeFailure("Helm failed (exit \(out.exitCode)). Check Helm configuration on this runtime.")
        }
        return RuntimeKubernetesReply(output: out.stdout)
    }

    // MARK: - Validation Helpers

    private static func validContext(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.contains("\0")
            && name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    private static func validNamespace(_ name: String) -> Bool {
        name.count <= 63 && name.wholeMatch(of: /[a-z0-9](?:[-a-z0-9]*[a-z0-9])?/) != nil
    }

    private static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9.:_-]*/) != nil
    }

    private static func validChartName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil
    }

    private static func validVersion(_ version: String) -> Bool {
        version.wholeMatch(of: /v?[0-9][0-9A-Za-z.+-]*/) != nil
    }

    private static func resourceTarget(kind: String, name: String) throws -> String {
        guard validName(name) else { throw RuntimeFailure("Invalid Kubernetes resource name.") }
        return "\(kind)/\(name)"
    }

    private static func scope(
        context: String, isNamespaced: Bool, namespace: String?, allowAll: Bool
    ) throws -> [String] {
        guard validContext(context) else { throw RuntimeFailure("Choose a Kubernetes context.") }
        var flags = ["--context=\(context)", "--request-timeout=15s"]
        if isNamespaced {
            if let namespace, !namespace.isEmpty {
                guard validNamespace(namespace) else { throw RuntimeFailure("Invalid Kubernetes namespace.") }
                flags.append("--namespace=\(namespace)")
            } else if allowAll {
                flags.append("--all-namespaces")
            } else {
                throw RuntimeFailure("Choose a Kubernetes namespace.")
            }
        }
        return flags
    }

    private static func kubectlFailure(_ output: InfrastructureProcess.Output) -> String {
        if output.timedOut {
            return "kubectl timed out on the remote runtime. Check cluster connectivity."
        }
        let text = output.stderr.lowercased()
        if text.contains("forbidden") {
            return "Access denied. Check Kubernetes permissions on this runtime."
        } else if text.contains("unauthorized") || text.contains("credential") || text.contains("logged in") {
            return "Kubernetes authentication failed on this runtime."
        } else if text.contains("context") || text.contains("kubeconfig") {
            return "Check the kubeconfig on this runtime and refresh available contexts."
        } else if text.contains("notfound") {
            return "This resource was not found. Refresh and try again."
        } else if text.contains("connect") || text.contains("timeout") || text.contains("deadline exceeded") {
            return "Could not reach the cluster from this runtime."
        } else {
            return "kubectl failed (exit \(output.exitCode)) on this runtime."
        }
    }
}
