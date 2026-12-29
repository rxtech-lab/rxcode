// swift-tools-version: 6.2
import PackageDescription

#if os(Linux)
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1")
]
let crypto: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto")]
#else
let dependencies: [Package.Dependency] = []
let crypto: [Target.Dependency] = []
#endif

let package = Package(
    name: "RxCodeRuntime",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "RxCodeRuntimeCore", targets: ["RxCodeRuntimeCore"]),
        .library(name: "RuntimeProtocol", targets: ["RuntimeProtocol"]),
        .executable(name: "rxcode", targets: ["rxcode"])
    ],
    dependencies: dependencies + [
        .package(url: "https://github.com/rxtech-lab/RxAgentSDK.git", exact: "1.11.1")
    ],
    targets: [
        .target(name: "RuntimeProtocol", dependencies: crypto),
        .target(name: "RxCodeRuntimeCore", dependencies: ["RuntimeProtocol"]),
        .target(name: "RuntimeHost", dependencies: [
            "RuntimeProtocol", "RxCodeRuntimeCore",
            .product(name: "RxAgentHeadless", package: "RxAgentSDK"),
        ]),
        .executableTarget(name: "rxcode", dependencies: ["RuntimeHost"]),
        .testTarget(name: "RuntimeTests", dependencies: ["RuntimeHost"])
    ]
)
