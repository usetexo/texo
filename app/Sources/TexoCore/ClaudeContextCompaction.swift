import Foundation

/// Compatibility for continuation summaries exposed by older tmux bridges.
/// Shared with Android via `texo-layout::domain`.
public enum ClaudeContextCompaction {
    public static let message = "上下文已压缩"

    public static func notice(_ text: String) -> String? {
        LayoutKernel.reduceOptional("claude_compaction_notice", ["text": text])
    }
}
