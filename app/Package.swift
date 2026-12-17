// swift-tools-version: 6.0
import Foundation
import PackageDescription

//
let ghostty = Package.Dependency.package(
    url: "https://github.com/Lakr233/libghostty-spm.git",
    exact: "2.2.2026120701"
)

let cefRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Vendor/cef").path
let layoutRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Vendor/layout").path
let cefCxxSettings: [CXXSetting] = [
    .headerSearchPath("../../Vendor/cef"),
    .define("__STDC_CONSTANT_MACROS"),
    .define("__STDC_FORMAT_MACROS"),
    .unsafeFlags(["-fno-strict-aliasing", "-Wno-deprecated-declarations"]),
]
let cefLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-L\(cefRoot)/build/libcef_dll_wrapper", "-lcef_dll_wrapper"]),
    .linkedFramework("AppKit"),
    .linkedFramework("Cocoa"),
    .linkedFramework("IOSurface"),
]

let package = Package(
    name: "Texo",
    platforms: [.macOS("14.4")],
    products: [
        .executable(name: "TexoApp", targets: ["TexoApp"]),
        .executable(name: "TexoBrowserHost", targets: ["TexoBrowserHost"]),
        .executable(name: "ProfileFenceProcessFixture", targets: ["ProfileFenceProcessFixture"]),
        .library(name: "TexoCore", targets: ["TexoCore"]),
    ],
    dependencies: [ghostty],
    targets: [
        // Core tests import internals. Keep one optimized Core build for both
        // app and tests, without enabling testability on the app/dependencies.
        .target(name: "CTexoLayout", publicHeadersPath: "include",
                linkerSettings: [.unsafeFlags(["-L" + layoutRoot, "-ltexo_layout"])]),
        .target(name: "TexoCore", dependencies: ["CTexoLayout"],
            swiftSettings: [.unsafeFlags(["-enable-testing"])],
            linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name:"TexoBrowserHost", dependencies:["TexoCore"]),
        .executableTarget(name: "ProfileFenceProcessFixture", dependencies: ["TexoCore"],
            path: "Tests/Fixtures",
            exclude: ["BrowserAccountFixture.swift", "ProfileReferencePlanProcessFixture.swift",
                "ProfileDownloadDrainFixture.swift",
                "ProfileReferenceBrokerFixture.swift", "ProfileCEFClosureFixture.mm",
                "profile-store-identity-vectors.json"],
            sources: ["ProfileFenceProcessFixture.swift"]),
        .target(
            name: "CEFBridge",
            publicHeadersPath: "include",
            cxxSettings: cefCxxSettings,
            linkerSettings: cefLinkerSettings
        ),
        .executableTarget(
            name: "TexoHelper",
            cxxSettings: cefCxxSettings,
            linkerSettings: cefLinkerSettings
        ),
        .executableTarget(
            name: "TexoApp",
            dependencies: [
                "TexoCore",
                "CEFBridge",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
            ],
            swiftSettings: [.unsafeFlags(["-enable-testing"])],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "TexoAppTests",
            dependencies: ["TexoApp", "TexoCore"]
        ),
        .testTarget(
            name: "TexoCoreTests",
            dependencies: ["TexoCore"],
            exclude: ["Fixtures"]
        ),
    ],
    cxxLanguageStandard: .cxx20
)
