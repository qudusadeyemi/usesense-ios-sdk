// swift-tools-version: 5.9

import PackageDescription

// MediaPipe Tasks 0.10.21 (on-device face mesh), from a fixed release of this
// repository: Vision, Common and graph merged into one object whose only
// global symbols are the MPP* API (scripts/isolate-mediapipe-symbols.sh), so
// it cannot clash with an app's own glog, protobuf or TensorFlow Lite.
// A new MediaPipe build gets a new mediapipe-* release; never re-upload one.
let mediaPipeRelease = "https://github.com/qudusadeyemi/usesense-ios-sdk/releases/download/mediapipe-0.10.21-1"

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
        .binaryTarget(
            name: "MediaPipeTasksVision",
            url: "\(mediaPipeRelease)/MediaPipeTasksVision.xcframework.zip",
            checksum: "46d7d42fd3356065766152ec126f4e81ff609c9ea79b4b514b97b57038de3ff1"
        ),
        .binaryTarget(
            name: "MediaPipeTasksCommon",
            url: "\(mediaPipeRelease)/MediaPipeTasksCommon.xcframework.zip",
            checksum: "d9b84abbd1a8fbb2769dce512b7bf17928a89fbcb8b68340dad38b9b1726a077"
        ),
        .target(
            name: "UseSenseSDK",
            dependencies: ["MediaPipeTasksVision", "MediaPipeTasksCommon"],
            path: "Sources/UseSense",
            exclude: [],
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                // MediaPipe is C++; its module maps autolink the system
                // frameworks it needs.
                .linkedLibrary("c++"),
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
