//! An index into the original user-message events, independent of model notes
//! and compacted/skill-expanded conversation text. The event log owns the text.
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::Path,
};

#[derive(Default)]
pub struct Index(Vec<Source>);

struct Source {
    id: String,
    offset: u64,
    sha256: String,
    preview: String,
    chars: usize,
    images: usize,
    files: usize,
}

pub fn definition() -> Value {
    json!({"type":"function","function":{
        "name":"read_user_request",
        "description":"Read original user-message events independently of compaction, skill expansion and model-authored acceptance criteria. Omit request_id to list stable source IDs (paginated); supply one to read the original text in bounded character ranges and attachment references. Sources are historical user inputs; only the user can change scope, and chronology still matters. A source link proves provenance, not that a model's interpretation or checklist covers it.",
        "parameters":{"type":"object","additionalProperties":false,"properties":{
            "request_id":{"type":"string","minLength":1,"maxLength":64},
            "offset":{"type":"integer","minimum":0},
            "limit":{"type":"integer","minimum":1,"maximum":50},
            "start_char":{"type":"integer","minimum":0},
            "max_chars":{"type":"integer","minimum":1,"maximum":16000}},"required":[]}}})
}

impl Index {
    pub fn observe(&mut self, event: &Value, offset: u64) {
        if event["type"] != "user_message" || event["origin"] == "texo_supervision" {
            return;
        }
        let (Some(seq), Some(text)) = (event["seq"].as_u64(), event["text"].as_str()) else {
            return;
        };
        self.0.push(Source {
            id: format!("user-{seq}"),
            offset,
            sha256: crate::tools::text_hash(text),
            preview: text.chars().take(240).collect(),
            chars: text.chars().count(),
            images: event["images"].as_array().map_or(0, Vec::len),
            files: event["files"].as_array().map_or(0, Vec::len),
        });
    }

    fn metadata(source: &Source) -> Value {
        json!({"request_id":source.id,"text_sha256":source.sha256,"preview":source.preview,
            "total_chars":source.chars,"image_count":source.images,"file_count":source.files})
    }

    pub fn brief(&self) -> Value {
        json!({"total":self.0.len(),"sources":self.0.iter().enumerate()
            .filter(|(i,_)| *i == 0 || *i + 3 >= self.0.len())
            .map(|(_,s)|Self::metadata(s)).collect::<Vec<_>>(),
            "source":"original user_message events; read_user_request retrieves omitted text/sources",
            "interpretation":"Model-authored criteria and assumptions remain separate; links do not certify coverage or user approval."})
    }

    pub fn len(&self) -> usize {self.0.len()}
    /// Full original sources for a bounded independent-review brief. Never use
    /// compacted messages, title excerpts or silently clipped requirements.
    pub fn snapshot_since(&self, dir: &Path, start: usize, max_bytes: usize) -> Result<Value> {
        let mut sources = vec![];
        let mut remaining = max_bytes.checked_sub(2).context("Review source budget cannot hold an array")?;
        for source in self.0.iter().skip(start) {
            if source.chars > remaining {
                bail!("Original user requests exceed the independent review brief budget; requirements were not truncated");
            }
            let mut text = String::new();
            let mut offset = 0;
            loop {
                let entry = self.read(dir, &json!({"request_id":source.id,
                    "start_char":offset,"max_chars":16000}))?;
                text.push_str(entry["text"].as_str().context("Missing original request text")?);
                if text.len() > remaining {
                    bail!("Original user requests exceed the independent review brief budget; requirements were not truncated");
                }
                match entry["next_start_char"].as_u64() {
                    Some(next) => offset = next,
                    None => break,
                }
            }
            // Keep the existing review prompt's text-array interface. Provenance
            // is checked by read(), not repeated as per-source prompt overhead.
            let bytes = serde_json::to_vec(&text)?.len() + usize::from(!sources.is_empty());
            remaining = remaining.checked_sub(bytes).context(
                "Original user requests exceed the independent review brief budget; requirements were not truncated")?;
            sources.push(text);
        }
        Ok(json!(sources))
    }
    pub fn brief_since(&self, start:usize) -> Value {
        json!({"total":self.0.len().saturating_sub(start),"sources":self.0.iter().skip(start).rev().take(4).map(Self::metadata).collect::<Vec<_>>(),"source":"Original user messages in the current source scope"})
    }
    pub fn allows_since(&self, id:&str, start:usize) -> bool {self.0.iter().skip(start).any(|s|s.id==id)}
    pub fn read_since(&self, dir:&Path, args:&Value, start:usize) -> Result<Value> {
        if let Some(id)=args["request_id"].as_str() {
            if !self.allows_since(id,start) {bail!("Original request is outside the current user source scope");}
            return self.read(dir,args);
        }
        let mut args=args.clone();args["offset"]=json!(start.saturating_add(args["offset"].as_u64().unwrap_or(0) as usize));
        let mut result=self.read(dir,&args)?;result["total"]=json!(self.0.len().saturating_sub(start));
        if let Some(next)=result["next_offset"].as_u64() {result["next_offset"]=json!((next as usize).saturating_sub(start));}
        Ok(result)
    }

    pub fn validate_links(&self, args: &Value) -> Result<()> {
        for criterion in args["criteria"].as_array().into_iter().flatten() {
            for id in criterion["user_request_ids"]
                .as_array()
                .into_iter()
                .flatten()
            {
                if !self.0.iter().any(|s| id.as_str() == Some(s.id.as_str())) {
                    bail!(
                        "Unknown user_request_id {id}; use read_user_request to select original user-message sources"
                    );
                }
            }
        }
        Ok(())
    }

    pub fn validate_requirements(&self, dir: &Path, args: &Value) -> Result<()> {
        self.validate_links(args)?;
        for c in args["criteria"].as_array().into_iter().flatten() {
            if let Some(source) = c.get("source_requirement") {
                let id = source["request_id"].as_str().context("source_requirement needs request_id")?;
                let quote = source["quote"].as_str().filter(|s|!s.trim().is_empty()).context("source_requirement needs quote")?;
                // Read the original event, not expanded skills or model summaries.
                let mut start = 0;
                let mut text = String::new();
                loop {
                    let part = self.read(dir,&json!({"request_id":id,"start_char":start,"max_chars":16000}))?;
                    text.push_str(part["text"].as_str().unwrap_or(""));
                    match part["next_start_char"].as_u64() { Some(next) => start=next, None => break }
                }
                if !text.contains(quote) { bail!("source_requirement.quote is not in the original user request"); }
            }
        }
        Ok(())
    }

    pub fn read(&self, dir: &Path, args: &Value) -> Result<Value> {
        crate::tool_schema::validate(&definition()["function"]["parameters"], args)?;
        let Some(id) = args["request_id"].as_str() else {
            let offset = args["offset"].as_u64().unwrap_or(0).min(usize::MAX as u64) as usize;
            let limit = args["limit"].as_u64().unwrap_or(20) as usize;
            let selected: Vec<_> = self
                .0
                .iter()
                .skip(offset)
                .take(limit)
                .map(Self::metadata)
                .collect();
            let next = offset.saturating_add(selected.len());
            return Ok(json!({"ok":true,"total":self.0.len(),"sources":selected,
                "next_offset":(next < self.0.len()).then_some(next)}));
        };
        let source = self
            .0
            .iter()
            .find(|s| s.id == id)
            .context("Unknown user request ID; list original sources first")?;
        let mut file = File::open(dir.join("events.jsonl"))?;
        file.seek(SeekFrom::Start(source.offset))?;
        let mut line = String::new();
        BufReader::new(file.take(1024 * 1024)).read_line(&mut line)?;
        let event: Value = serde_json::from_str(&line)?;
        let text = event["text"]
            .as_str()
            .context("Original user-message text is unavailable")?;
        if event["type"] != "user_message"
            || format!("user-{}", event["seq"]) != id
            || crate::tools::text_hash(text) != source.sha256
        {
            bail!(
                "Original user-message event changed; refusing to associate it with the indexed source"
            );
        }
        let start = args["start_char"]
            .as_u64()
            .unwrap_or(0)
            .min(usize::MAX as u64) as usize;
        let limit = args["max_chars"].as_u64().unwrap_or(4000) as usize;
        let fragment: String = text.chars().skip(start).take(limit).collect();
        let next = start.saturating_add(fragment.chars().count());
        Ok(
            json!({"ok":true,"request_id":id,"text_sha256":source.sha256,"text":fragment,
            "start_char":start,"total_chars":source.chars,"truncated":start > 0 || next < source.chars,
            "next_start_char":(next < source.chars).then_some(next),
            "images":event["images"],"files":event["files"],
            "source":"original user_message event; historical input, not a model summary"}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn indexed(events: &[Value]) -> (tempfile::TempDir, Index) {
        let temp = tempfile::tempdir().unwrap();
        let mut index = Index::default();
        let mut log = String::new();
        for event in events {
            index.observe(event, log.len() as u64);
            log.push_str(&format!("{event}\n"));
        }
        std::fs::write(temp.path().join("events.jsonl"), log).unwrap();
        (temp, index)
    }

    #[test]
    fn review_snapshot_recovers_complete_paged_sources_and_chronology() {
        let text = format!("{}边界必须保留", "x".repeat(18000));
        let (temp, index) = indexed(&[
            json!({"type":"assistant_message","seq":1,"text":"not a user requirement"}),
            json!({"type":"user_message","seq":2,"text":text,"files":[{"path":"contract.txt"}]}),
            json!({"type":"user_message","seq":3,"text":"Correction supersedes the previous condition"}),
            json!({"type":"user_message","seq":4,"origin":"texo_supervision","text":"not user scope"}),
        ]);
        let sources = index.snapshot_since(temp.path(), 0, 32*1024).unwrap();
        assert_eq!(sources.as_array().unwrap().len(), 2);
        assert_eq!(sources[0], text);
        assert_eq!(sources[1], "Correction supersedes the previous condition");
        let original = index.read(temp.path(), &json!({"request_id":"user-2"})).unwrap();
        assert_eq!(original["files"][0]["path"], "contract.txt");
        assert_eq!(original["text_sha256"], crate::tools::text_hash(&text));
    }

    #[test]
    fn review_snapshot_respects_current_source_scope_before_budgeting() {
        let (temp, index) = indexed(&[
            json!({"type":"user_message","seq":1,"text":"old".repeat(20000)}),
            json!({"type":"user_message","seq":2,"text":"Only current scope"}),
        ]);
        assert!(index.snapshot_since(temp.path(), 0, 4096).is_err());
        let current = index.snapshot_since(temp.path(), 1, 4096).unwrap();
        assert_eq!(current.as_array().unwrap().len(), 1);
        assert_eq!(current[0], "Only current scope");
    }

    #[test]
    fn review_snapshot_rejects_byte_overflow_instead_of_clipping_unicode_or_escaping() {
        for text in ["界".repeat(1500), "\"\\".repeat(1500)] {
            let (temp, index) = indexed(&[json!({"type":"user_message","seq":1,"text":text})]);
            assert!(index.snapshot_since(temp.path(), 0, 4096).is_err());
        }
    }

    #[test]
    fn review_snapshot_rechecks_original_event_integrity() {
        let (temp, index) = indexed(&[json!({"type":"user_message","seq":1,"text":"original"})]);
        std::fs::write(temp.path().join("events.jsonl"),
            "{\"type\":\"user_message\",\"seq\":1,\"text\":\"modified\"}\n").unwrap();
        assert!(index.snapshot_since(temp.path(), 0, 4096).is_err());
    }

    #[test]
    fn review_budget_counts_transmitted_text_instead_of_repeated_metadata() {
        let events = (1..=1000).map(|seq|
            json!({"type":"user_message","seq":seq,"text":"short"})).collect::<Vec<_>>();
        let (temp, index) = indexed(&events);
        let snapshot = index.snapshot_since(temp.path(), 0, 16*1024).unwrap();
        assert_eq!(snapshot.as_array().unwrap().len(), 1000);
        assert!(serde_json::to_vec(&snapshot).unwrap().len() < 16*1024);
    }
    #[test]
    fn only_original_user_events_are_indexed_and_reads_are_unicode_paged() {
        let temp = tempfile::tempdir().unwrap();
        let events = [
            json!({"type":"assistant_message","seq":1,"text":"invented scope"}),
            json!({"type":"user_message","seq":2,"text":"保留原要求","images":[{"id":"image"}],"files":[]}),
        ];
        let mut index = Index::default();
        let mut log = String::new();
        for event in events {
            index.observe(&event, log.len() as u64);
            log.push_str(&format!("{event}\n"));
        }
        std::fs::write(temp.path().join("events.jsonl"), &log).unwrap();
        assert_eq!(index.brief()["total"], 1);
        let first = index
            .read(temp.path(), &json!({"request_id":"user-2","max_chars":2}))
            .unwrap();
        assert_eq!(first["text"], "保留");
        assert_eq!(first["next_start_char"], 2);
        assert_eq!(first["images"][0]["id"], "image");
        assert_eq!(
            index
                .read(temp.path(), &json!({"request_id":"user-2","start_char":2}))
                .unwrap()["text"],
            "原要求"
        );
        assert!(
            index
                .validate_links(&json!({"criteria":[{"user_request_ids":["user-1"]}]}))
                .is_err()
        );
        index.validate_requirements(temp.path(),&json!({"criteria":[{"source_requirement":{"request_id":"user-2","quote":"原要求"}}]})).unwrap();
        assert!(index.validate_requirements(temp.path(),&json!({"criteria":[{"source_requirement":{"request_id":"user-2","quote":"invented scope"}}]})).is_err());
        std::fs::write(
            temp.path().join("events.jsonl"),
            log.replace("保留", "更改"),
        )
        .unwrap();
        assert!(
            index
                .read(temp.path(), &json!({"request_id":"user-2"}))
                .is_err()
        );
        assert!(
            index
                .read(temp.path(), &json!({"max_chars":16001}))
                .is_err()
        );
    }
}
