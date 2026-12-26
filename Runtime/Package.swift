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
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "RuntimeProtocol", targets: ["RuntimeProtocol"]),
        .executable(name: "rxcode", targets: ["rxcode"])
    ],
    dependencies: dependencies,
    targets: [
        .target(name: "RuntimeProtocol", dependencies: crypto),
        .target(name: "RuntimeHost", dependencies: ["RuntimeProtocol"]),
        .executableTarget(name: "rxcode", dependencies: ["RuntimeHost"]),
        .testTarget(name: "RuntimeTests", dependencies: ["RuntimeHost"])
    ]
)
