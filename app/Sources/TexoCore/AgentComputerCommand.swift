import Foundation
import CoreGraphics

/// Value-only desktop commands. Validate the entire batch before posting any input.
public struct AgentComputerCommand: Decodable, Sendable {
    public let action: String
    public let pid: Int32?
    public let display_id: UInt32?
    public let observation_id: String?
    public let steps: [Step]?

    public struct Step: Decodable, Sendable {
        public let type: String
        public let x: Double?
        public let y: Double?
        public let to_x: Double?
        public let to_y: Double?
        public let button: String?
        public let text: String?
        public let key: String?
        public let modifiers: [String]?
        public let dx: Int32?
        public let dy: Int32?
        public let ms: Int?
    }

    public static func decode(_ data: Data) throws -> Self {
        let command = try JSONDecoder().decode(Self.self, from: data)
        try command.validate()
        return command
    }

    private func validate() throws {
        guard ["status", "windows", "observe", "activate", "act"].contains(action) else {
            throw CommandError.invalid("未知桌面操作")
        }
        if action == "activate" || action == "act" {
            guard let pid, pid > 0 else { throw CommandError.invalid("需要目标应用的 pid") }
        }
        guard action == "act" else { return }
        guard let observation_id, !observation_id.isEmpty, observation_id.count <= 64,
              let steps, !steps.isEmpty, steps.count <= 40 else {
            throw CommandError.invalid("先 observe，再用 observation_id 提交 1–40 步操作")
        }
        var waiting = 0
        for step in steps {
            guard ["click", "move", "drag", "scroll", "text", "key", "wait"].contains(step.type),
                  step.button.map({ ["left", "right", "middle"].contains($0) }) ?? true,
                  step.modifiers.map({ $0.count <= 4 && $0.allSatisfy { ["command", "control", "option", "shift"].contains($0) } }) ?? true
            else { throw CommandError.invalid("无效的输入步骤") }
            if ["click", "move", "drag", "scroll"].contains(step.type) {
                guard let x = step.x, let y = step.y, x.isFinite, y.isFinite else {
                    throw CommandError.invalid("鼠标步骤需要有效的 x 和 y")
                }
            }
            if step.type == "drag" {
                guard let x = step.to_x, let y = step.to_y, x.isFinite, y.isFinite else {
                    throw CommandError.invalid("拖动需要 to_x 和 to_y")
                }
            }
            if step.type == "text" {
                guard let text = step.text, text.count <= 2000 else { throw CommandError.invalid("文字最多 2000 字") }
            }
            if step.type == "key" {
                guard let key = step.key, Self.keyCodes[key.lowercased()] != nil else {
                    throw CommandError.invalid("不支持的按键，请使用单个英文字母、数字或命名按键")
                }
            }
            if step.type == "scroll" {
                guard step.dx != nil || step.dy != nil,
                      abs(Int(step.dx ?? 0)) <= 2000, abs(Int(step.dy ?? 0)) <= 2000 else {
                    throw CommandError.invalid("滚动 dx、dy 范围为 -2000 到 2000")
                }
            }
            let duration = step.ms ?? (step.type == "drag" ? 300 : 0)
            guard (0...10000).contains(duration) else { throw CommandError.invalid("等待或拖动时长超过范围") }
            if step.type == "wait" || step.type == "drag" { waiting += duration }
        }
        guard waiting <= 10000 else { throw CommandError.invalid("一次操作的等待和拖动总时长最多 10 秒") }
    }

    /// Virtual key positions, independent of display scale. Text uses Unicode instead.
    public static let keyCodes: [String: UInt16] = [
        "a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,
        "q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,
        "6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,
        "]":30,"o":31,"u":32,"[":33,"i":34,"p":35,"enter":36,"return":36,
        "l":37,"j":38,"'":39,"k":40,";":41,"\\":42,",":43,"/":44,"n":45,"m":46,".":47,
        "tab":48,"space":49,"`":50,"backspace":51,"escape":53,"delete":117,
        "home":115,"end":119,"pageup":116,"pagedown":121,
        "left":123,"right":124,"down":125,"up":126,
        "f1":122,"f2":120,"f3":99,"f4":118,"f5":96,"f6":97,"f7":98,"f8":100,
        "f9":101,"f10":109,"f11":103,"f12":111
    ]

    public enum CommandError: LocalizedError {
        case invalid(String)
        public var errorDescription: String? { switch self { case let .invalid(message): return message } }
    }
}

/// Maps a particular saved screenshot to Quartz global points (top-left origin).
public struct AgentComputerObservation: Sendable {
    public let id: String
    public let displayID: UInt32
    public let bounds: CGRect
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let pid: Int32
    public let captured: Date

    public init(id: String, displayID: UInt32, bounds: CGRect, pixelWidth: Int, pixelHeight: Int, pid: Int32, captured: Date) {
        self.id = id; self.displayID = displayID; self.bounds = bounds
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.pid = pid; self.captured = captured
    }

    public func point(x: Double, y: Double) throws -> CGPoint {
        guard pixelWidth > 0, pixelHeight > 0, bounds.width > 0, bounds.height > 0,
              x.isFinite, y.isFinite, x >= 0, y >= 0, x < Double(pixelWidth), y < Double(pixelHeight) else {
            throw AgentComputerCommand.CommandError.invalid("坐标超出这张截图，请重新观察")
        }
        return CGPoint(x: bounds.minX + x * bounds.width / Double(pixelWidth),
                       y: bounds.minY + y * bounds.height / Double(pixelHeight))
    }

    public func matches(id: String, pid: Int32, now: Date, displayBounds: CGRect) -> Bool {
        self.id == id && self.pid == pid && now.timeIntervalSince(captured) >= 0
            && now.timeIntervalSince(captured) <= 60 && displayBounds == bounds
    }
}
