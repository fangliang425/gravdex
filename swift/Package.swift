// swift-tools-version: 5.9
import PackageDescription
import Foundation

// CLT ships Swift Testing separately from its default compiler plugin directory.
let testingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: testingPlugins)
    ? [.unsafeFlags(["-Xfrontend", "-plugin-path", "-Xfrontend", testingPlugins])] : []

let package = Package(
    name: "Gravdex",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "GravdexCore", targets: ["GravdexCore"]),
        .executable(name: "Gravdex", targets: ["Gravdex"])
    ],
    targets: [
        .target(name: "GravdexCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "Gravdex", dependencies: ["GravdexCore"]),
        .testTarget(name: "GravdexTests", dependencies: ["GravdexCore"], swiftSettings: testSettings)
    ]
)
