// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftAgentKitExamples",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        .package(name: "SwiftAgentKit", path: ".."),
    ],
    targets: [
        .target(name: "ExampleSupport", dependencies: [
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
        ]),
        .executableTarget(name: "BasicExample", dependencies: [
            "ExampleSupport",
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
        ]),
        .executableTarget(name: "OpenAIExample", dependencies: [
            "ExampleSupport",
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
            .product(name: "SwiftAgentKitOpenAI", package: "SwiftAgentKit"),
        ]),
        .executableTarget(name: "OpenAICompatibleExample", dependencies: [
            "ExampleSupport",
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
            .product(name: "SwiftAgentKitOpenAI", package: "SwiftAgentKit"),
        ]),
        .executableTarget(name: "AnthropicExample", dependencies: [
            "ExampleSupport",
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
            .product(name: "SwiftAgentKitAnthropic", package: "SwiftAgentKit"),
        ]),
        .executableTarget(name: "AppleExample", dependencies: [
            "ExampleSupport",
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
            .product(name: "SwiftAgentKitApple", package: "SwiftAgentKit"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
