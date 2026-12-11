// swift-tools-version:5.5

import PackageDescription

let package = Package(
    name: "HeapInspector",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(name: "HeapInspector", targets: ["HeapInspector"])
    ],
    targets: [
        .target(
            name: "HeapInspector",
            path: "src",
            publicHeadersPath: "include",
            cSettings: [
                // The sources import their headers by name, as CocoaPods and the framework project do
                .headerSearchPath("include/HeapInspector")
            ],
            linkerSettings: [
                .linkedFramework("UIKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .testTarget(
            name: "HeapInspectorTests",
            dependencies: ["HeapInspector"],
            path: "Tests/HeapInspectorTests"
        ),
        .testTarget(
            name: "HeapInspectorSwiftTests",
            dependencies: ["HeapInspector"],
            path: "Tests/HeapInspectorSwiftTests"
        )
    ]
)
