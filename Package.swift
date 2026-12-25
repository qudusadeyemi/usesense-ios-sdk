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
        // Optional Human at Address: address capture, check-ins, door
        // photos, visits and background observation. Links CoreLocation,
        // MapKit, BackgroundTasks and UserNotifications; call
        // AddressCheck.register() (or AddressCheck.configure) at launch.
        .library(
            name: "UseSenseAddress",
            targets: ["UseSenseAddress"]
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
            name: "UseSenseAddress",
            dependencies: ["UseSenseSDK"],
            path: "Sources/UseSenseAddress",
            resources: [
                .process("Resources"),
            ]
        ),
        .target(
            name: "UseSenseAR",
            dependencies: ["UseSenseAddress", "UseSenseSDK"],
            path: "Sources/UseSenseAR",
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                .linkedFramework("ARKit"),
            ]
        ),
        .testTarget(
            name: "UseSenseAddressTests",
            dependencies: ["UseSenseAddress", "UseSenseSDK"],
            path: "Tests/UseSenseAddressTests"
        ),
        .testTarget(
            name: "UseSenseARTests",
            dependencies: ["UseSenseAR", "UseSenseAddress", "UseSenseSDK"],
            path: "Tests/UseSenseARTests"
        ),
        .testTarget(
            name: "UseSenseSDKTests",
            dependencies: ["UseSenseSDK"],
            path: "Tests/UseSenseTests"
        ),
    ]
)
