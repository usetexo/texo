use super::input::Key;
use crate::protocol::{Attachment, id};
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{fs::OpenOptions, io::Read, os::unix::fs::OpenOptionsExt, path::Path};

#[derive(Default)]
pub struct Editor {
    pub text: String,
    cursor: usize,
}

impl Editor {
    pub fn edit(&mut self, key: Key) -> Result<()> {
        let prev = || {
            self.text[..self.cursor]
                .char_indices()
                .next_back()
                .map_or(0, |(i, _)| i)
        };
        let next = || {
            self.cursor
                + self.text[self.cursor..]
                    .chars()
                    .next()
                    .map_or(0, char::len_utf8)
        };
        match key {
            Key::Text(s) => {
                ensure!(
                    self.text.len() + s.len() <= 128 * 1024,
                    "Input exceeds 128 KiB"
                );
                self.text.insert_str(self.cursor, &s);
                self.cursor += s.len();
            }
            Key::Left => self.cursor = prev(),
            Key::Right => self.cursor = next(),
            Key::Home => self.cursor = 0,
            Key::End => self.cursor = self.text.len(),
            Key::Back => {
                let start = prev();
                self.text.drain(start..self.cursor);
                self.cursor = start;
            }
            Key::Delete => {
                let end = next();
                self.text.drain(self.cursor..end);
            }
            _ => {}
        }
        Ok(())
    }
    pub fn view(&self, columns: usize, rows: usize) -> String {
        let text = format!(
            "{}▏{}",
            &self.text[..self.cursor],
            &self.text[self.cursor..]
        );
        let lines = super::viewport::wrap(&text, columns.max(1));
        let cursor_line = lines
            .partition_point(|(offset, _)| *offset <= self.cursor)
            .saturating_sub(1);
        let start = (cursor_line + 1).saturating_sub(rows);
        lines
            .iter()
            .skip(start)
            .take(rows)
            .map(|(_, line)| *line)
            .collect::<Vec<_>>()
            .join("\n")
    }
}

#[derive(Default)]
pub struct Composer {
    pub editor: Editor,
    pub attachments: Vec<Attachment>,
    pub target: Option<String>,
    pending: Option<String>,
    pub queued: bool,
}
impl Composer {
    pub fn locked(&self) -> bool {
        self.pending.is_some() || self.queued
    }
    pub fn empty(&self) -> bool {
        self.editor.text.is_empty() && self.attachments.is_empty()
    }
    pub fn attach(&mut self, path: &Path) -> Result<String> {
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .context("Invalid attachment name")?;
        ensure!(name.len() <= 256, "Name exceeds 256 bytes");
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(path)?;
        ensure!(file.metadata()?.is_file(), "Choose a regular file");
        let mut bytes = Vec::new();
        file.take(6 * 1024 * 1024 + 1).read_to_end(&mut bytes)?;
        ensure!(bytes.len() <= 6 * 1024 * 1024, "Attachment exceeds 6 MiB");
        let mime = match path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str()
        {
            "png" if bytes.starts_with(b"\x89PNG\r\n\x1a\n") => "image/png",
            "jpeg" | "jpg" if bytes.starts_with(b"\xff\xd8\xff") => "image/jpeg",
            "gif" if bytes.starts_with(b"GIF8") => "image/gif",
            "webp" if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") => {
                "image/webp"
            }
            "pdf" if bytes.starts_with(b"%PDF-") && bytes.windows(5).any(|v| v == b"%%EOF") => {
                "application/pdf"
            }
            "png" | "jpeg" | "jpg" | "gif" | "webp" | "pdf" => {
                anyhow::bail!("Invalid image or PDF")
            }
            _ => {
                ensure!(
                    bytes.len() <= 512 * 1024 && std::str::from_utf8(&bytes).is_ok(),
                    "Expected UTF-8 text up to 512 KiB"
                );
                "text/plain"
            }
        };
        let image = mime.starts_with("image/");
        let similar = self
            .attachments
            .iter()
            .filter(|a| a.mime.starts_with("image/") == image)
            .count();
        ensure!(similar < if image { 8 } else { 16 }, "Too many attachments");
        let size: usize = self
            .attachments
            .iter()
            .map(|a| {
                a.base64.len() / 4 * 3 - a.base64.bytes().rev().take_while(|c| *c == b'=').count()
            })
            .sum();
        ensure!(
            size + bytes.len() <= 12 * 1024 * 1024,
            "Attachments exceed 12 MiB"
        );
        self.attachments.push(Attachment {
            name: name.into(),
            mime: mime.into(),
            base64: STANDARD.encode(bytes),
        });
        Ok(format!("Attached {name}"))
    }
    pub fn submit(&mut self, current: Option<&str>, queue: bool) -> Result<Option<Value>> {
        ensure!(!self.locked(), "Draft is awaiting delivery");
        ensure!(
            !self.editor.text.trim().is_empty() || !self.attachments.is_empty(),
            "Empty draft"
        );
        if queue && current.is_some() {
            self.queued = true;
            return Ok(None);
        }
        if !queue && self.target.is_some() {
            ensure!(
                self.target.as_deref() == current,
                "Turn ended; draft retained. Ctrl-Q submits for the next turn"
            );
        }
        let (images, files): (Vec<_>, Vec<_>) = self
            .attachments
            .iter()
            .partition(|a| a.mime.starts_with("image/"));
        let request = id("tui");
        let mut cmd = json!({"type":"prompt","request_id":request,"text":self.editor.text,"images":images,"files":files});
        if !queue && let Some(turn) = current {
            cmd["type"] = "steer".into();
            cmd["expected_turn_id"] = turn.into();
        }
        self.pending = Some(request);
        Ok(Some(cmd))
    }
    pub fn accepted(&self, e: &Value) -> bool {
        self.pending.is_some()
            && e["type"] == "user_message"
            && e["request_id"].as_str() == self.pending.as_deref()
    }
    pub fn receipt(&mut self, e: &Value) {
        if self.pending.is_none() {
            return;
        }
        match e["type"].as_str() {
            Some("user_message") if e["request_id"].as_str() == self.pending.as_deref() => {
                *self = Self::default()
            }
            Some(
                "protocol_error" | "steer_rejected" | "prompt_rejected" | "configuration_required",
            ) => self.pending = None,
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stale_turn_keeps_everything() {
        let mut c = Composer::default();
        c.editor.edit(Key::Text("draft".into())).unwrap();
        c.target = Some("old".into());
        assert!(c.submit(Some("new"), false).is_err());
        let cmd = c.submit(Some("old"), false).unwrap().unwrap();
        assert_eq!(cmd["expected_turn_id"], "old");
        c.receipt(&json!({"type":"steer_rejected","expected_turn_id":"old"}));
        assert!(!c.locked());
        assert_eq!(c.editor.text, "draft");
    }
    #[test]
    fn attachment_only_exact_bytes() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("a.png");
        let bytes = b"\x89PNG\r\n\x1a\n\0";
        std::fs::write(&path, bytes).unwrap();
        let mut c = Composer::default();
        c.attach(&path).unwrap();
        assert!(c.attach(&tmp.path().join("missing")).is_err());
        let cmd = c.submit(None, false).unwrap().unwrap();
        assert_eq!(cmd["text"], "");
        assert_eq!(cmd["images"][0]["mime"], "image/png");
        assert_eq!(
            STANDARD
                .decode(cmd["images"][0]["base64"].as_str().unwrap())
                .unwrap(),
            bytes
        );
        assert_eq!(c.attachments.len(), 1);
    }
}
