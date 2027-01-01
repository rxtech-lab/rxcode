// swift-tools-version: 6.2
import PackageDescription

#if os(Linux)
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    .package(url: "https://github.com/swiftlang/swift-toolchain-sqlite.git", exact: "1.0.9")
]
let crypto: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
// Linked statically, so the runtime works on hosts without libsqlite3.
let sqlite: [Target.Dependency] = [.product(name: "SwiftToolchainCSQLite", package: "swift-toolchain-sqlite")]
#else
let dependencies: [Package.Dependency] = []
let crypto: [Target.Dependency] = []
let sqlite: [Target.Dependency] = []
#endif

let package = Package(
    name: "RxCodeRuntime",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "AgentMemory", targets: ["AgentMemory"]),
        .library(name: "RxCodeRuntimeCore", targets: ["RxCodeRuntimeCore"]),
        .library(name: "RuntimeProtocol", targets: ["RuntimeProtocol"]),
        .library(name: "RuntimeTerminals", targets: ["RuntimeTerminals"]),
        .executable(name: "rxcode", targets: ["rxcode"])
    ],
    dependencies: dependencies + [
        .package(url: "https://github.com/rxtech-lab/RxAgentSDK.git", exact: "1.11.2"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.13.0"),
    ],
    targets: [
        .target(name: "AgentMemory", dependencies: crypto + sqlite),
        .target(name: "RuntimeProtocol", dependencies: ["AgentMemory"] + crypto),
        .target(name: "RxCodeRuntimeCore", dependencies: ["RuntimeProtocol"]),
        .target(name: "CTerminal", linkerSettings: [.linkedLibrary("util", .when(platforms: [.linux]))]),
        .target(name: "RuntimeTerminals", dependencies: [
            "RuntimeProtocol", "CTerminal", .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]),
        .target(name: "RuntimeHost", dependencies: [
            "AgentMemory", "RuntimeProtocol", "RuntimeTerminals", "RxCodeRuntimeCore",
            .product(name: "RxAgentHeadless", package: "RxAgentSDK"),
        ]),
        .executableTarget(name: "rxcode", dependencies: ["RuntimeHost"]),
        .testTarget(name: "RuntimeTests", dependencies: ["AgentMemory", "RuntimeHost", "RuntimeTerminals"] + crypto)
    ]
)
