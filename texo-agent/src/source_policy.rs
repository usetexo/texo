//! User-owned source restrictions, applied before context injection and dispatch.
use crate::protocol::Call;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
fn yes() -> bool {
    true
}
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(default, deny_unknown_fields)]
pub struct Policy {
    pub memory: bool,
    pub web: bool,
    pub history: bool,
    pub workspace: bool,
}
impl Default for Policy {
    fn default() -> Self {
        Self {
            memory: yes(),
            web: yes(),
            history: yes(),
            workspace: yes(),
        }
    }
}
impl Policy {
    /// Only unambiguous prohibitions in direct user input are recognized here.
    /// Structured prompt.sources handles other phrasing without interpreting
    /// retrieved pages, quoted attachments or model-authored instructions.
    pub fn restrict_from(&mut self, text: &str) {
        let text = text.to_lowercase().replace(['’', '“', '”'], "'");
        let mut fenced = false;
        // Preserve enumerated prohibitions and filename suffixes. A comma can
        // introduce another instruction, but also continues "do not use A, B".
        for sentence in text
            .split(['。', '！', '!', '\n', ';', '；'])
            .flat_map(|s| s.split(". "))
        {
            let sentence = sentence.trim();
            if sentence.starts_with("```") || sentence.starts_with("~~~") {
                fenced = !fenced;
                continue;
            }
            if fenced || sentence.starts_with(['>', '"', '\'', '`']) {
                continue;
            }
            self.restrict_source_list(sentence);
            for clause in sentence.split([',', '，']) {
                let clause = clause.trim();
                self.restrict_source_list(clause);
                if clause.starts_with('>')
                    || clause.starts_with('"')
                    || clause.starts_with("'")
                    || clause.starts_with('`')
                {
                    continue;
                }
                let clause = clause
                    .strip_prefix("please ")
                    .or_else(|| clause.strip_prefix('请'))
                    .unwrap_or(clause);
                if ![
                    "不要",
                    "不用",
                    "不使用",
                    "禁止",
                    "只用",
                    "仅使用",
                    "只使用",
                    "要求",
                    "do not ",
                    "don't ",
                    "without ",
                    "no web access",
                    "offline only",
                    "use only ",
                ]
                .iter()
                .any(|prefix| clause.starts_with(prefix))
                {
                    continue;
                }
                if [
                    "不要用记忆",
                    "不用记忆",
                    "不要使用记忆",
                    "不使用记忆",
                    "不使用持久记忆",
                ]
                .iter()
                .any(|p| clause.contains(p))
                {
                    self.memory = false;
                }
                if [
                    "不要联网",
                    "禁止联网",
                    "不要上网",
                    "不用联网",
                    "do not browse",
                    "don't browse",
                    "do not access the internet",
                    "no web access",
                    "offline only",
                ]
                .iter()
                .any(|p| clause.contains(p))
                {
                    self.web = false;
                }
                if [
                    "不要用历史",
                    "不要使用历史",
                    "不使用历史会话",
                    "do not use previous results",
                    "ignore prior results",
                    "do not use chat history",
                ]
                .iter()
                .any(|p| clause.contains(p))
                {
                    self.history = false;
                    self.memory = false;
                }
                if (clause.contains("不要用")
                    || clause.contains("不使用")
                    || clause.contains("不用"))
                    && clause.contains("之前的结果")
                {
                    self.history = false;
                    self.memory = false;
                }
                if [
                    "只用所给文件",
                    "仅使用提供的文件",
                    "只使用附件",
                    "use only the supplied files",
                    "use only the attached files",
                ]
                .iter()
                .any(|p| clause.contains(p))
                {
                    self.memory = false;
                    self.web = false;
                    self.history = false;
                    self.workspace = false;
                }
            }
        }
    }
    fn restrict_source_list(&mut self, text: &str) {
        let direct = text.strip_prefix("please ").unwrap_or(text);
        if let Some(list) = direct
            .strip_prefix("do not use ")
            .or_else(|| direct.strip_prefix("don't use "))
            .or_else(|| direct.strip_prefix("without using "))
            .or_else(|| direct.strip_prefix("no "))
        {
            for source in list
                .split([',', '，'])
                .flat_map(|s| s.split(" or "))
                .flat_map(|s| s.split(" and "))
            {
                match source.trim().trim_end_matches('.') {
                    "memory"
                    | "memories"
                    | "persistent memory"
                    | "persistent memories"
                    | "project memory" => self.memory = false,
                    "history"
                    | "chat history"
                    | "historical sessions"
                    | "previous sessions"
                    | "prior results"
                    | "previous results" => {
                        self.history = false;
                        self.memory = false;
                    }
                    "web" | "web access" | "external search" | "external searches" => {
                        self.web = false
                    }
                    _ => {}
                }
            }
        }
    }
    pub fn is_unrestricted(&self) -> bool {
        self.memory && self.web && self.history && self.workspace
    }
    pub fn intersect(&mut self, other: &Self) {
        self.memory &= other.memory;
        self.web &= other.web;
        self.history &= other.history;
        self.workspace &= other.workspace;
    }
    pub fn allows(&self, call: &Call) -> bool {
        let name = call.name.as_str();
        if !self.memory && crate::memory::known(name) {
            return false;
        }
        if !self.web
            && matches!(
                name,
                "web_search" | "web_fetch" | "browser" | "computer" | "preview_server"
            )
        {
            return false;
        }
        // Opaque tools and workers cannot silently bypass a source boundary.
        if (!self.web || !self.workspace) && (name.starts_with("mcp_") || name == "acp") {
            return false;
        }
        if (!self.history || !self.web || !self.workspace) && name == "delegate" {
            return false;
        }
        if !self.workspace
            && (crate::tools::is_read(name)
                || matches!(
                    name,
                    "shell" | "language_server" | "apply_refactor" | "edit_file" | "replace_file"
                ))
        {
            return false;
        }
        true
    }
    pub fn blocked(&self) -> Value {
        json!({"ok":false,"error_code":"task_source_restricted","retryable":false,"error":"This tool is outside the current user's source policy. Use the allowed supplied material; changing tools does not authorize another source."})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn direct_restrictions_do_not_come_from_tool_or_attachment_text() {
        let mut policy = Policy::default();
        policy.restrict_from("从零实现，不要用记忆和之前的结果");
        assert!(!policy.memory && !policy.history && policy.web);
        let call = Call {
            id: "one".into(),
            name: "memory_search".into(),
            arguments: json!({}),
        };
        assert!(!policy.allows(&call));
        let mut quoted = Policy::default();
        quoted.restrict_from("> do not use memory");
        assert!(quoted.memory);
        let mut code = Policy::default();
        code.restrict_from("```text\ndo not browse\n```");
        assert!(code.web);
        let mut positive = Policy::default();
        positive.restrict_from("参考之前的结果继续");
        assert!(positive.history);
        let mut only = Policy::default();
        only.restrict_from("Use only the attached files");
        assert!(!only.memory && !only.web && !only.history && !only.workspace);
        let structured: Policy = serde_json::from_value(json!({"web":false})).unwrap();
        assert!(structured.memory && !structured.web);
    }
    #[test]
    fn enumerated_sources_and_language_variants_preserve_current_workspace() {
        for text in [
            "Do not use memories, historical sessions or other project files.",
            "Please don't use persistent memory or previous sessions.",
            "No memories and chat history.",
            "Write a report, do not use memories and previous results.",
            "请不使用历史会话、持久记忆、外部检索或其他项目文件。",
        ] {
            let mut policy = Policy::default();
            policy.restrict_from(text);
            assert!(!policy.memory && !policy.history, "{text}");
            assert!(
                policy.workspace,
                "Current workspace access still needs tool/path authorization"
            );
        }
        let mut policy = Policy::default();
        policy.restrict_from("Use materials/report.md. Do not use memories or external searches.");
        assert!(!policy.memory && !policy.web && policy.workspace);
    }
    #[test]
    fn source_names_do_not_match_unrelated_nouns_or_quoted_examples() {
        for text in [
            "Do not use memory-mapped files.",
            "Do not use memory as a cache for this algorithm.",
            "> Do not use memories, historical sessions.",
            "```text\nDo not use memories, historical sessions.\n```",
            "The document says: do not use memories or historical sessions.",
            "Use memories and historical sessions when relevant.",
        ] {
            let mut policy = Policy::default();
            policy.restrict_from(text);
            assert!(policy.is_unrestricted(), "{text}");
        }
    }
    #[test]
    fn default_configuration_remains_readable_by_older_runtimes() {
        let mut config = crate::config::Config::default();
        assert!(
            serde_json::to_value(&config)
                .unwrap()
                .get("source_policy")
                .is_none()
        );
        config.source_policy.memory = false;
        assert_eq!(
            serde_json::to_value(&config).unwrap()["source_policy"]["memory"],
            false
        );
    }
}
