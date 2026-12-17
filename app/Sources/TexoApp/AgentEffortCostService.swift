import Foundation

/// Inspects the bundled CLI away from the main actor.
enum AgentEffortCostService {
    static func read() async -> ([String: [String: Double]], String?) {
        await Task.detached(priority: .utility) { () -> ([String: [String: Double]], String?) in
            guard
                let ctx = Bundle.main.executableURL?
                    .deletingLastPathComponent()
                    .appendingPathComponent("texo"),
                FileManager.default.isExecutableFile(atPath: ctx.path)
            else { return ([:], nil) }
            let process = Process()
            process.executableURL = ctx
            process.arguments = ["effort-costs"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return ([:], nil) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let models = root["models"] as? [String: Any]
            else { return ([:], nil) }
            let table = models.compactMapValues { row in
                (row as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.doubleValue } ?? [:]
            }
            return (table, root["default"] as? String)
        }.value
    }

}
