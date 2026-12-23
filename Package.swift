// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Quillframe",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Quillframe", targets: ["QuillframeApp"])],
    targets: [
        .target(name: "QuillframeCore"),
        .target(name: "QuillframeEditor"),
        .target(name: "QuillframeWorkspace"),
        .executableTarget(
            name: "QuillframeApp",
            dependencies: ["QuillframeCore", "QuillframeEditor", "QuillframeWorkspace"]
        ),
        .testTarget(name: "QuillframeCoreTests", dependencies: ["QuillframeCore"]),
        .testTarget(name: "QuillframeEditorTests", dependencies: ["QuillframeEditor"]),
        .testTarget(name: "QuillframeWorkspaceTests", dependencies: ["QuillframeWorkspace"])
    ]
)
