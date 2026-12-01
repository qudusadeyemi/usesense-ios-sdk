// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "UseSenseSDK",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(
            name: "UseSenseSDK",
            targets: ["UseSenseSDK"]
        ),
        // Optional door scan (Human at Address Phase 2b). The only product
        // that links ARKit; call UseSenseAR.register() at launch.
        .library(
            name: "UseSenseAR",
            targets: ["UseSenseAR"]
        ),
    ],
    targets: [
        .target(
            name: "UseSenseSDK",
            dependencies: [],
            path: "Sources/UseSense",
            exclude: [],
            resources: [
                .process("Resources"),
            ]
        ),
        .target(
            name: "UseSenseAR",
            dependencies: ["UseSenseSDK"],
            path: "Sources/UseSenseAR",
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                .linkedFramework("ARKit"),
            ]
        ),
        .testTarget(
            name: "UseSenseARTests",
            dependencies: ["UseSenseAR", "UseSenseSDK"],
            path: "Tests/UseSenseARTests"
        ),
        .testTarget(
            name: "UseSenseSDKTests",
            dependencies: ["UseSenseSDK"],
            path: "Tests/UseSenseTests"
        ),
    ]
)
