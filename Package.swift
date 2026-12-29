// swift-tools-version: 5.9

import PackageDescription

// MediaPipe Tasks 0.10.21 (on-device face mesh), from a fixed release of this
// repository: Vision, Common and graph merged into one object whose only
// global symbols are the MPP* API (scripts/isolate-mediapipe-symbols.sh), so
// it cannot clash with an app's own glog, protobuf or TensorFlow Lite.
// A new MediaPipe build gets a new mediapipe-* release; never re-upload one.
let mediaPipeRelease = "https://github.com/qudusadeyemi/usesense-ios-sdk/releases/download/mediapipe-0.10.21-2"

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
            checksum: "e10729ee36589fc3f807ceaa07ccc4977aaca5e381f55d9557142f19deaf650c"
        ),
        .binaryTarget(
            name: "MediaPipeTasksCommon",
            url: "\(mediaPipeRelease)/MediaPipeTasksCommon.xcframework.zip",
            checksum: "1692b1f93f485a63e34d5c9188591f00e5384f527f0e57da46a5c59754eb3560"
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
