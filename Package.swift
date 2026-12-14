// swift-tools-version: 5.7
import PackageDescription
import Foundation

let package = Package(
    name: "LidAware",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "LidAware", targets: ["LidAware"]),
               .executable(name: "LidAwareHelper", targets: ["LidAwareHelper"])],
    targets: [
        .target(name: "LidAwareCore"),
        .executableTarget(name: "LidAwareHelper", dependencies: ["LidAwareCore"]),
        .executableTarget(name: "LidAware", dependencies: ["LidAwareCore"], path: ".",
            exclude: ["LidAware.xcodeproj", "ci_scripts", "CLAUDE.md", "CLAUDE.local.md", "LidAware.dmg.sha256", "Sources", "Tests", "scripts", "docs", "Localization", "README.md", "TODO.md",
                      "AppIcon.icns", "build.sh", "release.sh", "make-icon.sh", "Info.plist",
                      "LidAware.app", "LidAware.dmg", "LidAware", "dmg-staging", "rw.dmg"]
                .filter { FileManager.default.fileExists(atPath: $0) },
            sources: ["LidAware.swift"]),
        .testTarget(name: "LidAwareCoreTests", dependencies: ["LidAwareCore"])
    ]
)
