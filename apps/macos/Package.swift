// swift-tools-version:5.9
import Foundation
import PackageDescription

// The agent chat, pinned like apps/ios and apps/windows (scripts/pins.sh keeps them in step).
// ZURAFA_CHAT_SRC=<checkout> builds against a local one instead, to try unpushed changes; it rewrites
// Package.resolved, which `scripts/pins.sh check` then flags: git checkout it before committing.
let chat: Package.Dependency = ProcessInfo.processInfo.environment["ZURAFA_CHAT_SRC"].map { .package(path: $0) }
    ?? .package(url: "https://github.com/devjasha/zurafa-chat", revision: "fca05ca753d0a2d2e9377e5cb16726545220d52a")

let package = Package(
    name: "Zurafa",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", from: "2.4.1"),
        chat,
        .package(url: "https://github.com/mgriebling/SwiftMath", from: "1.7.3"),
        .package(path: "../GhosttyVt"),
    ],
    targets: [
        .executableTarget(
            name: "Zurafa",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "MarkdownUI", package: "swift-markdown-ui"),
                .product(name: "AgentChat", package: "zurafa-chat"),
                .product(name: "SwiftMath", package: "SwiftMath"),
                .product(name: "GhosttyVt", package: "GhosttyVt"),
            ],
            resources: [.copy("Resources/Zurafa-iOS-Default-1024@1x.png"), .copy("Resources/zurafa-star.png"), .copy("Resources/zurafa-menubar.png"),
                        .copy("Resources/brands"), .copy("Resources/AppIcons"),
                        .copy("Resources/SymbolsNerdFontMono-Regular.ttf"), .copy("Resources/SymbolsNerdFont-LICENSE.txt"),
                        .copy("Resources/themes"), .copy("Resources/Themes-LICENSE.txt"), .copy("Resources/Ghostty-LICENSE.txt")]),
        .testTarget(name: "ZurafaTests", dependencies: ["Zurafa"]),
    ]
)
