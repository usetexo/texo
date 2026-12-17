import Foundation
import Testing
@testable import TexoCore

@Suite("业务宿主释放记录")
struct NativeBusinessReleaseTests {
    static let boot = Date(timeIntervalSince1970: 1_800_000_000)
    static let before = boot.addingTimeInterval(-3600)
    static let after = boot.addingTimeInterval(60)

    static func record(_ overrides: [String: Any?] = [:]) throws -> Data {
        var value: [String: Any] = [
            "protocol": 1, "runtime": "texo-native-business", "resource": "16777229:20664909",
            "outcome": "quiesced", "phase": "released", "reason": "gui_shutdown",
            "epoch": UUID().uuidString.lowercased(), "nativeSHA256": String(repeating: "ab", count: 32),
            "pid": 4242, "mode": "gui",
        ]
        for (key, item) in overrides { value[key] = item }
        return try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
    }

    @Test("同一启动内 resource 完全一致时通过")
    func exactMatch() throws {
        let match = try NativeBusinessRelease.validate(try Self.record(), resource: "16777229:20664909",
                                                       written: Self.after, bootTime: Self.boot)
        #expect(match == .exact)
    }

    @Test("重启后仅 st_dev 变化、inode 不变、记录早于本次启动时通过")
    func rebootChangesDevice() throws {
        let match = try NativeBusinessRelease.validate(try Self.record(), resource: "16777233:20664909",
                                                       written: Self.before, bootTime: Self.boot)
        #expect(match == .previousBoot)
    }

    @Test("st_dev 变化但记录写于本次启动之后、或启动时间未知时拒绝")
    func deviceChangeWithinBoot() throws {
        for (written, boot) in [(Self.after, Self.boot), (Self.before, nil), (nil, Self.boot)] as [(Date?, Date?)] {
            #expect(throws: CocoaError.self) {
                try NativeBusinessRelease.validate(try Self.record(), resource: "16777233:20664909",
                                                   written: written, bootTime: boot)
            }
        }
    }

    @Test("inode 不同或 resource 格式被篡改时拒绝", arguments: [
        "16777233:20664910", "16777229:20664910", "20664909", "x:20664909", "16777233:20664909:1", "",
    ])
    func mismatchedResource(resource: String) throws {
        #expect(throws: CocoaError.self) {
            try NativeBusinessRelease.validate(try Self.record(), resource: resource,
                                               written: Self.before, bootTime: Self.boot)
        }
    }

    @Test("记录中 resource 被篡改时即使跨重启也拒绝", arguments: [
        "16777229:1", "abc:20664909", "16777229", "16777229:20664909:0",
    ])
    func tamperedRecordedResource(recorded: String) throws {
        #expect(throws: CocoaError.self) {
            try NativeBusinessRelease.validate(try Self.record(["resource": recorded]), resource: "16777233:20664909",
                                               written: Self.before, bootTime: Self.boot)
        }
    }

    @Test("跨重启时其他字段异常的记录仍被拒绝")
    func malformedRecord() throws {
        let cases: [[String: Any?]] = [
            ["outcome": "blocked"], ["phase": "draining"], ["reason": "crash"], ["protocol": 2],
            ["runtime": "other"], ["epoch": "not-a-uuid"], ["nativeSHA256": "zz"], ["resource": nil],
            ["outcome": nil], ["epoch": nil],
        ]
        for overrides in cases {
            let bytes = try Self.record(overrides)
            for resource in ["16777229:20664909", "16777233:20664909"] {
                #expect(throws: CocoaError.self, "\(overrides) @ \(resource)") {
                    try NativeBusinessRelease.validate(bytes, resource: resource, written: Self.before, bootTime: Self.boot)
                }
            }
        }
    }

    @Test("非 JSON 或超长记录拒绝")
    func unreadable() throws {
        for bytes in [Data("not json".utf8), Data("[]".utf8), Data(repeating: 0x20, count: 65537)] {
            #expect(throws: CocoaError.self) {
                try NativeBusinessRelease.validate(bytes, resource: "16777229:20664909",
                                                   written: Self.before, bootTime: Self.boot)
            }
        }
    }

    @Test("从磁盘读取：缺失放行，旧启动写下的记录按文件时间放行")
    func fromDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-release-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/run", withIntermediateDirectories: true)
        try NativeBusinessRelease.validate(root: root, resource: "16777233:20664909", bootTime: Self.boot)
        let path = root + "/run/business-host-release.json"
        try Self.record().write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: Self.before], ofItemAtPath: path)
        try NativeBusinessRelease.validate(root: root, resource: "16777233:20664909", bootTime: Self.boot)
        try FileManager.default.setAttributes([.modificationDate: Self.after], ofItemAtPath: path)
        #expect(throws: CocoaError.self) {
            try NativeBusinessRelease.validate(root: root, resource: "16777233:20664909", bootTime: Self.boot)
        }
    }

    @Test("历史 ctx 释放收据保留相同身份与释放门槛")
    func legacyRuntime() throws {
        #expect(try NativeBusinessRelease.validate(Self.record(["runtime": "ctx-native-business"]),
            resource: "16777229:20664909", written: Self.after, bootTime: Self.boot) == .exact)
        for field in [["outcome": "blocked"], ["phase": "draining"], ["resource": "16777229:1"],
                      ["epoch": "bad"], ["nativeSHA256": "bad"], ["reason": "crash"]] {
            var value: [String: Any?] = ["runtime": "ctx-native-business"]
            for (key, item) in field { value[key] = item }
            #expect(throws: CocoaError.self) {
                try NativeBusinessRelease.validate(Self.record(value), resource: "16777229:20664909",
                    written: Self.after, bootTime: Self.boot)
            }
        }
    }

    @Test("本机启动时间可读且早于现在")
    func bootTime() throws {
        let boot = try #require(NativeBusinessRelease.currentBootTime())
        #expect(boot < Date())
    }
}
