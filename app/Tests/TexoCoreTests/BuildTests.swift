import Testing
@testable import TexoCore

@Test func coreVersionTracksTheBundledComponentAndSupportsOlderBundles() {
    #expect(Build.coreSHA(info: ["CFBundleVersion": "release", "TexoCoreBuildSHA": "component"]) == "component")
    #expect(Build.coreSHA(info: ["CFBundleVersion": "release"]) == "release")
    #expect(Build.coreSHA(info: ["CFBundleVersion": "release", "TexoCoreBuildSHA": ""]) == "release")
    #expect(Build.coreSHA(info: [:]) == "unknown")
    #expect(!Build.compatible("old-core", Build.coreSHA(info: ["TexoCoreBuildSHA": "new-core"])))
}

@Test func appVersionDisplaysReleaseAndBuildSeparately() {
    let info = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "abcdef12"]
    #expect(Build.displayVersion(info: info) == "v0.1.0 (abcdef12)")
    #expect(Build.coreSHA(info: info) == "abcdef12")
    #expect(Build.displayVersion(info: ["CFBundleVersion": "abcdef12"]) == "abcdef12")
    #expect(Build.displayVersion(info: ["CFBundleShortVersionString": "0.1.0"]) == "v0.1.0")
}
