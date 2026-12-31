import Foundation

nonisolated enum MLXRuntimeInstaller {
    enum InstallError: LocalizedError {
        case unsupportedMac
        var errorDescription: String? { "MLX models need a Mac with Apple silicon." }
    }

    static func locate() -> LlamaRuntimeInstaller.Runtime? {
        let component = FlowcyComponent.mlx
        guard LlamaRuntimeInstaller.isAppleSilicon, component.complete(at: component.folder) else { return nil }
        return .init(path: component.payload(in: component.folder).appending(path: "Contents/MacOS/FlowcyMLX").path,
                     version: LocalRuntimeComponent.mlxSwiftVersion)
    }

    static func install() async throws -> LlamaRuntimeInstaller.Runtime {
        guard LlamaRuntimeInstaller.isAppleSilicon else { throw InstallError.unsupportedMac }
        _ = try await ComponentStore.shared.install(.mlx)
        guard let runtime = locate() else { throw ComponentError.integrity }
        return runtime
    }
}
