import Foundation

nonisolated enum KubeKind: String, CaseIterable, Sendable, Identifiable {
    case nodes, namespaces, events
    case pods, deployments, statefulsets, daemonsets, replicasets, replicationcontrollers, jobs, cronjobs
    case configmaps, secrets, resourcequotas, limitranges, poddisruptionbudgets, priorityclasses, runtimeclasses, leases
    case mutatingwebhookconfigurations, validatingwebhookconfigurations, validatingadmissionpolicies, validatingadmissionpolicybindings
    case horizontalpodautoscalers, verticalpodautoscalers
    case services, endpointslices, endpoints, ingresses, ingressclasses, networkpolicies
    case gateways = "gateways.gateway.networking.k8s.io"
    case gatewayclasses = "gatewayclasses.gateway.networking.k8s.io"
    case httproutes = "httproutes.gateway.networking.k8s.io"
    case grpcroutes = "grpcroutes.gateway.networking.k8s.io"
    case referencegrants = "referencegrants.gateway.networking.k8s.io"
    case persistentvolumeclaims, persistentvolumes, storageclasses, csidrivers, csinodes, volumeattachments
    case deviceclasses, resourceslices, resourceclaims, resourceclaimtemplates
    case serviceaccounts, roles, rolebindings, clusterroles, clusterrolebindings, customresourcedefinitions

    static let workloads: [KubeKind] = [
        .pods, .deployments, .daemonsets, .statefulsets, .replicasets, .replicationcontrollers, .jobs, .cronjobs
    ]

    var id: Self { self }
    var isNamespaced: Bool {
        switch self {
        case .nodes, .namespaces, .priorityclasses, .runtimeclasses, .mutatingwebhookconfigurations,
             .validatingwebhookconfigurations, .validatingadmissionpolicies, .validatingadmissionpolicybindings,
             .ingressclasses, .gatewayclasses, .persistentvolumes, .storageclasses, .csidrivers, .csinodes,
             .volumeattachments, .deviceclasses, .resourceslices, .clusterroles, .clusterrolebindings,
             .customresourcedefinitions: false
        default: true
        }
    }

    var metadataOnly: Bool {
        switch self {
        case .nodes, .namespaces, .events, .pods, .deployments, .statefulsets, .daemonsets, .replicasets,
             .replicationcontrollers, .jobs, .cronjobs, .services, .ingresses, .persistentvolumeclaims,
             .persistentvolumes: false
        default: true
        }
    }

    var title: String {
        switch self {
        case .statefulsets: "Stateful Sets"
        case .daemonsets: "Daemon Sets"
        case .replicasets: "Replica Sets"
        case .replicationcontrollers: "Replication Controllers"
        case .cronjobs: "Cron Jobs"
        case .configmaps: "Config Maps"
        case .resourcequotas: "Resource Quotas"
        case .limitranges: "Limit Ranges"
        case .poddisruptionbudgets: "Pod Disruption Budgets"
        case .priorityclasses: "Priority Classes"
        case .runtimeclasses: "Runtime Classes"
        case .mutatingwebhookconfigurations: "Mutating Webhooks"
        case .validatingwebhookconfigurations: "Validating Webhooks"
        case .validatingadmissionpolicies: "Admission Policies"
        case .validatingadmissionpolicybindings: "Admission Policy Bindings"
        case .horizontalpodautoscalers: "Horizontal Pod Autoscalers"
        case .verticalpodautoscalers: "Vertical Pod Autoscalers"
        case .endpointslices: "Endpoint Slices"
        case .ingressclasses: "Ingress Classes"
        case .networkpolicies: "Network Policies"
        case .gateways: "Gateways"
        case .gatewayclasses: "Gateway Classes"
        case .httproutes: "HTTP Routes"
        case .grpcroutes: "gRPC Routes"
        case .referencegrants: "Reference Grants"
        case .persistentvolumeclaims: "Volume Claims"
        case .persistentvolumes: "Persistent Volumes"
        case .storageclasses: "Storage Classes"
        case .csidrivers: "CSI Drivers"
        case .csinodes: "CSI Nodes"
        case .volumeattachments: "Volume Attachments"
        case .deviceclasses: "Device Classes"
        case .resourceslices: "Resource Slices"
        case .resourceclaims: "Resource Claims"
        case .resourceclaimtemplates: "Resource Claim Templates"
        case .serviceaccounts: "Service Accounts"
        case .rolebindings: "Role Bindings"
        case .clusterroles: "Cluster Roles"
        case .clusterrolebindings: "Cluster Role Bindings"
        case .customresourcedefinitions: "Custom Resource Definitions"
        default: rawValue.capitalized
        }
    }
}
