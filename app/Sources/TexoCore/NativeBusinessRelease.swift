import Darwin
import Foundation

/// Validates `run/business-host-release.json`, the quiesced proof a previous
/// business host leaves when it exits cleanly.
///
/// The lease resource is `st_dev:st_ino` of the workspace root. macOS assigns
/// the data volume a new `st_dev` on every boot while the inode is stable, so a
/// proof written before a reboot never matches the current resource exactly.
/// A device-only mismatch is accepted when the inode is unchanged and the proof
/// predates the current boot; any other mismatch or malformed proof is refused.
public enum NativeBusinessRelease {
    public static let reasons: Set<String> = ["gui_shutdown", "gui_handoff", "last_client", "parent_eof"]

    public enum Match: Equatable, Sendable {
        case exact
        case previousBoot
    }

    /// - Parameters:
    ///   - written: modification time of the proof file.
    ///   - bootTime: start of the current boot; `nil` disables the reboot path.
    @discardableResult
    public static func validate(_ bytes: Data, resource: String, written: Date?, bootTime: Date?) throws -> Match {
        guard bytes.count <= 65536, let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              value["protocol"] as? Int == 1,
              let runtime = value["runtime"] as? String,
              ["texo-native-business", "ctx-native-business"].contains(runtime),
              let recorded = value["resource"] as? String,
              value["outcome"] as? String == "quiesced", value["phase"] as? String == "released",
              let epoch = value["epoch"] as? String, UUID(uuidString: epoch) != nil,
              let reason = value["reason"] as? String, reasons.contains(reason),
              let sha = value["nativeSHA256"] as? String, sha.utf8.count == 64, sha.allSatisfy({ $0.isHexDigit })
        else { throw CocoaError(.fileReadCorruptFile) }
        if recorded == resource { return .exact }
        guard let old = parse(recorded), let now = parse(resource), old.inode == now.inode, old.device != now.device,
              let written, let bootTime, written < bootTime
        else { throw CocoaError(.fileReadCorruptFile) }
        return .previousBoot
    }

    /// Reads and validates the proof under `root`; a missing proof is accepted.
    public static func validate(root: String, resource: String, bootTime: Date? = currentBootTime()) throws {
        let path = root + "/run/business-host-release.json"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        try validate(bytes, resource: resource, written: written, bootTime: bootTime)
    }

    static func parse(_ resource: String) -> (device: UInt64, inode: UInt64)? {
        let parts = resource.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let device = UInt64(parts[0]), let inode = UInt64(parts[1]) else { return nil }
        return (device, inode)
    }

    public static func currentBootTime() -> Date? {
        var boot = timeval(), size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec) + TimeInterval(boot.tv_usec) / 1_000_000)
    }
}
