// swift-tools-version: 6.2
import PackageDescription
import CompilerPluginSupport

let isApplePlatform: Bool = {
    #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    return true
    #else
    return false
    #endif
}()

var products: [Product] = [
    .library(name: "SwiftAgentKit", targets: ["SwiftAgentKit"]),
    .library(name: "SwiftAgentKitOpenAI", targets: ["SwiftAgentKitOpenAI"]),
    .library(name: "SwiftAgentKitAnthropic", targets: ["SwiftAgentKitAnthropic"]),
    .library(name: "SwiftAgentKitMacros", targets: ["SwiftAgentKitMacros"]),
    .library(name: "SwiftAgentKitTesting", targets: ["SwiftAgentKitTesting"]),
]

var targets: [Target] = [
    .target(
        name: "SwiftAgentKit"
    ),
    .target(
        name: "SwiftAgentKitOpenAI",
        dependencies: ["SwiftAgentKit"]
    ),
    .target(
        name: "SwiftAgentKitAnthropic",
        dependencies: ["SwiftAgentKit"]
    ),
    .target(
        name: "SwiftAgentKitTesting",
        dependencies: ["SwiftAgentKit"]
    ),
    .target(
        name: "SwiftAgentKitMacros",
        dependencies: [
            "SwiftAgentKit",
            "SwiftAgentKitMacrosPlugin",
        ]
    ),
    .macro(
        name: "SwiftAgentKitMacrosPlugin",
        dependencies: [
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ]
    ),
]

var snippetDependencies: [Target.Dependency] = [
    "SwiftAgentKit",
    "SwiftAgentKitOpenAI",
    "SwiftAgentKitAnthropic",
    "SwiftAgentKitMacros",
]

var testTargets: [Target] = [
    .testTarget(
        name: "SwiftAgentKitTests",
        dependencies: ["SwiftAgentKit"]
    ),
    .testTarget(
        name: "SwiftAgentKitOpenAITests",
        dependencies: ["SwiftAgentKitOpenAI"],
        resources: [.copy("Fixtures")]
    ),
    .testTarget(
        name: "SwiftAgentKitAnthropicTests",
        dependencies: ["SwiftAgentKitAnthropic"],
        resources: [.copy("Fixtures")]
    ),
    .testTarget(
        name: "SwiftAgentKitTestingTests",
        dependencies: ["SwiftAgentKitTesting"]
    ),
    .testTarget(
        name: "SwiftAgentKitMacrosTests",
        dependencies: [
            "SwiftAgentKit",
            "SwiftAgentKitMacros",
            "SwiftAgentKitMacrosPlugin",
            .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
        ]
    ),
]

if isApplePlatform {
    snippetDependencies.append("SwiftAgentKitApple")
    snippetDependencies.append("SwiftAgentKitUI")
    products.append(.library(name: "SwiftAgentKitApple", targets: ["SwiftAgentKitApple"]))
    products.append(.library(name: "SwiftAgentKitUI", targets: ["SwiftAgentKitUI"]))
    targets.append(.target(name: "SwiftAgentKitApple", dependencies: ["SwiftAgentKit"]))
    targets.append(.target(name: "SwiftAgentKitUI", dependencies: ["SwiftAgentKit"]))
    testTargets.append(.testTarget(name: "SwiftAgentKitAppleTests", dependencies: ["SwiftAgentKitApple"]))
    testTargets.append(.testTarget(name: "SwiftAgentKitUITests", dependencies: ["SwiftAgentKitUI"]))
}

testTargets.append(
    .testTarget(
        name: "SwiftAgentKitSnippetsTests",
        dependencies: snippetDependencies
    )
)

let package = Package(
    name: "SwiftAgentKit",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: products,
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
    ],
    targets: targets + testTargets,
    swiftLanguageModes: [.v6]
)
