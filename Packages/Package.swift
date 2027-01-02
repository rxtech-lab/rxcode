// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RxCodePackages",
    defaultLocalization: "en",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "RxCodeExtensionSDK", targets: ["RxCodeExtensionSDK"]),
        .library(name: "RxCodeExtensionBuild", targets: ["RxCodeExtensionBuild"]),
        .library(name: "RxCodeExtensionDistribution", targets: ["RxCodeExtensionDistribution"]),
        .executable(name: "rxcode-extension", targets: ["rxcode-extension"]),
        .library(name: "RxCodeCore", targets: ["RxCodeCore"]),
        .library(name: "RxCodeChatKit", targets: ["RxCodeChatKit"]),
        .library(name: "RxCodeDesignKit", targets: ["RxCodeDesignKit"]),
        .library(name: "RxCodeEditor", targets: ["RxCodeEditor"]),
        .library(name: "RxCodeSync", targets: ["RxCodeSync"]),
        .library(name: "DiffView", targets: ["DiffView"]),
    ],
    dependencies: [
        .package(path: "../Runtime"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.13.0"),
        .package(url: "https://github.com/rxtech-lab/RxAttachmentField.git", from: "0.1.0"),
        .package(url: "https://github.com/nalexn/ViewInspector", from: "0.10.0"),
        .package(url: "https://github.com/rxtech-lab/RxAgentSDK.git", exact: "1.11.2"),
        .package(url: "https://github.com/SDWebImage/libwebp-Xcode", from: "1.5.0"),
        .package(url: "https://github.com/rxtech-lab/RxMobileBridge.git", from: "0.1.3"),
    ],
    targets: [
        .target(name: "RxCodeExtensionSDK", resources: [.process("Resources")]),
        .target(name: "CExternalDataReader"),
        .target(name: "RxCodeDesignKit", dependencies: ["RxCodeCore"]),
        .testTarget(name: "RxCodeDesignKitTests", dependencies: ["RxCodeDesignKit"]),
        .target(name: "CExtensionArchive", linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "RxCodeExtensionBuild", dependencies: ["RxCodeCore", "RxCodeExtensionDistribution", "CExtensionArchive"], resources: [.copy("../RxCodeExtensionSDK")]),
        .target(name: "RxCodeExtensionDistribution", resources: [.process("Resources")]),
        .executableTarget(name: "rxcode-extension", dependencies: ["RxCodeExtensionDistribution", "RxCodeExtensionBuild"]),
        .testTarget(name: "RxCodeExtensionBuildTests", dependencies: ["RxCodeExtensionBuild", "RxCodeExtensionDistribution"]),
        .testTarget(name: "RxCodeExtensionDistributionTests", dependencies: ["RxCodeExtensionDistribution"]),
        .target(
            name: "RxCodeCore",
            dependencies: [
                "CExternalDataReader",
                "RxCodeExtensionDistribution",
                "RxCodeExtensionSDK",
                .product(name: "AgentMemory", package: "Runtime"),
                .product(name: "RxAttachmentField", package: "RxAttachmentField"),
                .product(name: "libwebp", package: "libwebp-Xcode"),
            ],
            path: "Sources/RxCodeCore",
            resources: [
                .process("Resources"),
            ]
        ),
        .target(
            name: "RxCodeChatKit",
            dependencies: [
                .target(name: "CExtensionArchive", condition: .when(platforms: [.macOS])),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "RxCodeRuntimeCore", package: "Runtime"),
                .product(name: "RuntimeProtocol", package: "Runtime"),
                .product(name: "RuntimeTerminals", package: "Runtime", condition: .when(platforms: [.macOS])),
                .product(name: "RxMobilePairing", package: "RxMobileBridge"),
                .product(name: "RxMobilePairingUI", package: "RxMobileBridge"),
                .product(name: "RxAttachmentField", package: "RxAttachmentField"),
                "DiffView",
                "RxCodeCore",
                "RxCodeExtensionSDK",
                .product(name: "RxAgentSDK", package: "RxAgentSDK"),
                .product(name: "RxMobileAgentChatUI", package: "RxMobileBridge"),
                .product(name: "RxMobileVoice", package: "RxMobileBridge"),
                .product(name: "RxMobileVoiceUI", package: "RxMobileBridge"),
            ],
            path: "Sources/RxCodeChatKit",
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ]
        ),
        .target(
            name: "RxCodeSync",
            dependencies: [
                "RxCodeCore",
                .product(name: "RuntimeProtocol", package: "Runtime"),
                .product(name: "RxMobilePairing", package: "RxMobileBridge"),
                .product(name: "RxMobileAgentChat", package: "RxMobileBridge"),
                .product(name: "RxMobileVoice", package: "RxMobileBridge"),
            ],
            path: "Sources/RxCodeSync"
        ),
        .target(
            name: "RxCodeEditor",
            dependencies: ["RxCodeCore"],
            path: "Sources/RxCodeEditor"
        ),
        .target(
            name: "DiffView",
            dependencies: ["RxCodeCore"],
            path: "Sources/DiffView",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
            ]
        ),
        .testTarget(
            name: "DiffViewTests",
            dependencies: ["DiffView", "RxCodeCore"],
            path: "Tests/DiffViewTests"
        ),
        .testTarget(
            name: "RxCodeCoreTests",
            dependencies: ["RxCodeCore"],
            path: "Tests/RxCodeCoreTests"
        ),
        .testTarget(
            name: "RxCodeChatKitTests",
            dependencies: [
                "RxCodeChatKit",
                "RxCodeCore",
                "RxCodeSync",
                .product(name: "RuntimeProtocol", package: "Runtime"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "ViewInspector", package: "ViewInspector"),
            ],
            path: "Tests/RxCodeChatKitTests"
        ),
        .testTarget(
            name: "RxCodeEditorTests",
            dependencies: ["RxCodeEditor"],
            path: "Tests/RxCodeEditorTests"
        ),
        .testTarget(
            name: "RxCodeSyncTests",
            dependencies: ["RxCodeSync"],
            path: "Tests/RxCodeSyncTests"
        ),
    ]
)
