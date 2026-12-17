import Foundation
import Testing

@testable import TexoCore

@Suite("root 放哪")
struct PathsTests {
    @Test("开发版拿不到 TEXO_HOME 就必须拦下来")
    func devBuildWithoutHomeIsRefused() {
        let complaint = Paths.misplacedRootComplaint(requiresExplicitHome: true, environment: [:])
        #expect(complaint != nil)
        #expect(complaint?.contains("TEXO_HOME") == true, "得说清缺的是什么")
        #expect(complaint?.contains("tool/dev-run.sh") == false, "不引用已排除的内部开发脚本")

        #expect(Paths.misplacedRootComplaint(
            requiresExplicitHome: true, environment: ["TEXO_HOME": ""]
        ) != nil)
    }

    @Test("开发版带着自己的 root 就放行")
    func devBuildWithItsOwnHomeIsFine() {
        #expect(Paths.misplacedRootComplaint(
            requiresExplicitHome: true, environment: ["TEXO_HOME": "/Users/x/.texo-dev"]
        ) == nil)
    }

    @Test("正式版本来就该跑在默认 root 上，一个字都不许说")
    func theReleaseBuildIsNeverComplainedAbout() {
        #expect(Paths.misplacedRootComplaint(
            requiresExplicitHome: false, environment: [:]
        ) == nil)
    }

    @Test("TEXO_HOME 决定 root，没有就是 ~/.texo")
    func rootFollowsTheEnvironment() {
        #expect(Paths.root(texoHome: "/Users/x/.texo-dev", home: "/Users/x") == "/Users/x/.texo-dev")
        #expect(Paths.root(texoHome: nil, home: "/Users/x") == "/Users/x/.texo")
        #expect(Paths.root(texoHome: "", home: "/Users/x") == "/Users/x/.texo")
    }

    @Test("内部共存版内置独立默认数据根，且仍允许 TEXO_HOME 显式覆盖")
    func dedicatedDefaultHomeNameIsolatesCoexistingEdition() {
        #expect(Paths.root(texoHome: nil, home: "/Users/x", defaultHomeName: ".texo-dev") == "/Users/x/.texo-dev")
        #expect(Paths.root(texoHome: "/tmp/probe", home: "/Users/x", defaultHomeName: ".texo-dev") == "/tmp/probe")
        #expect(Paths.normalizeHomeName(" ../bad ") == ".texo")
        #expect(Paths.normalizeHomeName("") == ".texo")
    }
}
