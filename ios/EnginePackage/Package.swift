// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.
//
// Local Swift package wrapping the gomobile-built Go torrent engine
// (anacrolix/torrent, source in ../../engine). Engine.xcframework is a CI
// build product (see .github/workflows/ios.yml "Build Go Torrent Engine"
// step) and is gitignored — it does not exist in a fresh checkout, so Xcode
// package resolution only succeeds after the gomobile bind step has run.
// The binary target name must match the framework/module name ("Engine"),
// which is what `import Engine` in Runner/AppDelegate.swift resolves to.

import PackageDescription

let package = Package(
    name: "EnginePackage",
    platforms: [
        .iOS("15.6")
    ],
    products: [
        .library(name: "Engine", targets: ["Engine"])
    ],
    targets: [
        .binaryTarget(
            name: "Engine",
            path: "Engine.xcframework"
        )
    ]
)
