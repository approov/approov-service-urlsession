// swift-tools-version:5.9
import Foundation
import PackageDescription
// The version main is at — must match the top CHANGELOG entry, in lock-step with the podspec
// s.version and the runtime user-property string. Bump all three (and add the CHANGELOG entry)
// in a PR; the "Release Current Main Branch" CI job (release.yml) then tags main at this version.
let releaseTAG = "4.0.0"
// SDK package version (used for both iOS and watchOS)
let sdkVersion: Version = "4.0.0"
let useMiniSDK = ProcessInfo.processInfo.environment["APPROOV_USE_MINI_SDK"] == "1"
let miniSDKPath = ProcessInfo.processInfo.environment["APPROOV_MINI_SDK_PATH"] ?? "../core-service-layers-testing/mock-sdk/ios"

let approovPackageName = useMiniSDK ? "mock-sdk-ios" : "approov-ios-sdk"
let packagePlatforms: [SupportedPlatform] = useMiniSDK
    ? [
        .iOS(.v15),
        .watchOS(.v9),
        .macOS(.v13),
    ]
    : [
        .iOS(.v15),
        .watchOS(.v9),
    ]
var packageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-http-structured-headers.git", from: "1.0.0"),
]
if useMiniSDK {
    packageDependencies.append(.package(name: "mock-sdk-ios", path: miniSDKPath))
} else {
    packageDependencies.append(.package(url: "https://github.com/approov/approov-ios-sdk.git", exact: sdkVersion))
}

var packageTargets: [Target] = [
    .target(
        name: "ApproovURLSessionPackage",
        dependencies: [
            .product(name: "Approov", package: approovPackageName),
            .product(name: "RawStructuredFieldValues", package: "swift-http-structured-headers")
        ],
        path: "Sources/ApproovURLSession",
        exclude: ["README.md", "LICENSE", "util/sig/LICENSE"]
    )
]

if useMiniSDK {
    packageTargets.append(
        .testTarget(
            name: "ApproovURLSessionMiniSDKTests",
            dependencies: [
                "ApproovURLSessionPackage",
                .product(name: "Approov", package: "mock-sdk-ios"),
                .product(name: "MockSDKTestSupport", package: "mock-sdk-ios")
            ],
            path: "Tests/ApproovURLSessionMiniSDKTests"
        )
    )
}

// The optional product needs SwiftNIO SSL, which needs Swift 6.2. An older compiler builds the other products.
var optionalProducts: [Product] = []
#if compiler(>=6.2)
packageDependencies += [
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.98.0"),
    .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.27.0"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.39.1"),
    .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.24.0"),
]
let iosOnly = TargetDependencyCondition.when(platforms: [.iOS])
let nioProducts: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio", condition: iosOnly),
    .product(name: "NIOHTTP1", package: "swift-nio", condition: iosOnly),
    .product(name: "NIOHTTP2", package: "swift-nio-http2", condition: iosOnly),
    .product(name: "NIOTLS", package: "swift-nio", condition: iosOnly),
    .product(name: "NIOSSL", package: "swift-nio-ssl", condition: iosOnly),
    .product(name: "NIOTransportServices", package: "swift-nio-transport-services", condition: iosOnly)
]

packageTargets.append(.target(name: "ApproovURLSessionNIOSSL", dependencies: [
    .target(name: "ApproovURLSessionPackage", condition: iosOnly)
] + nioProducts))
optionalProducts.append(.library(name: "ApproovURLSessionNIOSSL", targets: ["ApproovURLSessionNIOSSL"]))
if useMiniSDK {
    packageTargets.append(.testTarget(name: "ApproovNIOSSLTests", dependencies: [
        .target(name: "ApproovURLSessionNIOSSL", condition: iosOnly),
        .target(name: "ApproovURLSessionPackage", condition: iosOnly),
        .product(name: "Approov", package: "mock-sdk-ios", condition: iosOnly),
        .product(name: "MockSDKTestSupport", package: "mock-sdk-ios", condition: iosOnly),
        .product(name: "NIOPosix", package: "swift-nio", condition: iosOnly)
    ] + nioProducts))
}
#endif

let package = Package(
    name: "ApproovURLSessionPackage",
    platforms: packagePlatforms,
    products: optionalProducts + [
        // Combined library for iOS and watchOS
        .library(
            name: "ApproovURLSessionPackage",
            targets: ["ApproovURLSessionPackage"]
        ),
        .library(
            name: "ApproovURLSessionDynamic",
            type: .dynamic,
            targets: ["ApproovURLSessionPackage"]
        )
    ],
    dependencies: packageDependencies,
    targets: packageTargets
)
