//! Optional panel observer, scoped to the foreground generation only. Reviewers,
//! compaction and workers cannot leak their thinking into the main transcript.
use anyhow::Result;
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    collections::BTreeMap,
    future::Future,
    time::{Duration, Instant},
};

type Emit = Box<dyn FnMut(&str, Value) -> Result<()> + Send>;
tokio::task_local! { static CURRENT: RefCell<Observer>; }

struct Thought {
    text: String,
    pending: String,
    flushed: Instant,
}
struct Observer {
    emit: Emit,
    prefix: String,
    attempt: usize,
    phase: String,
    thoughts: BTreeMap<String, Thought>,
}
impl Observer {
    fn finish(&mut self) -> Result<()> {
        for (item, thought) in std::mem::take(&mut self.thoughts) {
            (self.emit)(
                "reasoning_message",
                json!({"item":item,"text":thought.text}),
            )?;
        }
        Ok(())
    }
    fn phase(&mut self, phase: &str, fields: Value) -> Result<()> {
        if self.phase == phase {
            return Ok(());
        }
        self.phase = phase.into();
        let mut fields = fields;
        fields["phase"] = phase.into();
        fields["attempt"] = self.attempt.into();
        (self.emit)("model_activity", fields)
    }
}
impl Drop for Observer {
    fn drop(&mut self) {
        // Cancellation drops the scoped future; retain the last batched fragments too.
        let _ = self.finish();
    }
}
fn update(f: impl FnOnce(&mut Observer) -> Result<()>) -> Result<()> {
    CURRENT
        .try_with(|o| f(&mut o.borrow_mut()))
        .unwrap_or(Ok(()))
}
/// Structured foreground diagnostics that do not belong in the transcript.
pub fn event(kind: &str, fields: &Value) -> Result<()> {
    update(|o| (o.emit)(kind, fields.clone()))
}
pub async fn observe<T>(
    emit: impl FnMut(&str, Value) -> Result<()> + Send + 'static,
    future: impl Future<Output = Result<T>>,
) -> Result<T> {
    CURRENT
        .scope(
            RefCell::new(Observer {
                emit: Box::new(emit),
                prefix: crate::protocol::id("thought"),
                attempt: 0,
                phase: String::new(),
                thoughts: BTreeMap::new(),
            }),
            async {
                let result = future.await;
                update(Observer::finish)?;
                result
            },
        )
        .await
}
pub fn attempt(number: usize) -> Result<()> {
    update(|o| {
        o.attempt = number;
        o.phase.clear();
        o.phase("waiting", json!({}))
    })
}
pub fn retry(next: usize, delay_ms: u64) -> Result<()> {
    update(|o| {
        o.finish()?;
        o.phase("retrying", json!({"next_attempt":next,"delay_ms":delay_ms}))
    })
}
pub fn network_wait() -> Result<()> {
    update(|o| {
        o.finish()?;
        (o.emit)("notice", json!({"reason":"network_waiting"}))?;
        o.phase("waiting_network", json!({}))
    })
}
pub fn image_rejected(route: &crate::image_support::Rejection) -> Result<()> {
    update(|o| (o.emit)("notice", json!({
        "reason":"image_input_unsupported","image_rejection":route,
        "message":"接口明确拒绝图片输入；原图已保留，改用文字占位重试一次。需要看图或验证画面时，请切换支持图片的模型。"
    })))
}
pub fn phase(name: &str) -> Result<()> {
    update(|o| o.phase(name, json!({})))
}
pub fn reasoning(block: &str, text: &str) -> Result<()> {
    crate::generation::reasoning(block, text)?;
    if text.is_empty() {
        return Ok(());
    }
    update(|o| {
        o.phase("reasoning", json!({}))?;
        let item = format!("{}-{}-{block}", o.prefix, o.attempt);
        let fresh = !o.thoughts.contains_key(&item);
        let t = o.thoughts.entry(item.clone()).or_insert_with(|| Thought {
            text: String::new(),
            pending: String::new(),
            flushed: Instant::now(),
        });
        t.text.push_str(text);
        t.pending.push_str(text);
        // Show the first fragment immediately, then batch fast token streams.
        if fresh || t.flushed.elapsed() >= Duration::from_millis(200) {
            (o.emit)(
                "reasoning_delta",
                json!({"item":item,"text":std::mem::take(&mut t.pending)}),
            )?;
            t.flushed = Instant::now();
        }
        Ok(())
    })
}

/// Authoritative public summary at completion (also covers non-streaming APIs).
pub fn summary(block: &str, text: &str) -> Result<()> {
    if text.is_empty() {
        return Ok(());
    }
    update(|o| {
        let item = format!("{}-{}-{block}", o.prefix, o.attempt);
        o.thoughts.insert(
            item,
            Thought {
                text: text.into(),
                pending: String::new(),
                flushed: Instant::now(),
            },
        );
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};
    #[tokio::test]
    async fn batches_fragments_separates_retries_and_finishes_on_error() {
        let events = Arc::new(Mutex::new(vec![]));
        let captured = events.clone();
        let result: Result<()> = observe(
            move |kind, data| {
                captured.lock().unwrap().push((kind.to_owned(), data));
                Ok(())
            },
            async {
                attempt(1)?;
                for _ in 0..1000 {
                    reasoning("a", "思")?;
                }
                retry(2, 500)?;
                attempt(2)?;
                reasoning("a", "second")?;
                anyhow::bail!("fixture failed")
            },
        )
        .await;
        assert!(result.is_err());
        let events = events.lock().unwrap();
        assert!(
            events
                .iter()
                .filter(|(k, _)| k == "reasoning_delta")
                .count()
                < 10
        );
        let full: Vec<_> = events
            .iter()
            .filter(|(k, _)| k == "reasoning_message")
            .collect();
        assert_eq!(full.len(), 2);
        assert_eq!(full[0].1["text"], "思".repeat(1000));
        assert_eq!(full[1].1["text"], "second");
        assert_ne!(full[0].1["item"], full[1].1["item"]);
        assert!(
            events
                .iter()
                .any(|(_, v)| v["phase"] == "retrying" && v["next_attempt"] == 2)
        );
    }
    #[tokio::test]
    async fn cancellation_flushes_tail_and_observer_does_not_leak_into_spawned_work() {
        let events = Arc::new(Mutex::new(vec![]));
        let captured = events.clone();
        let (ready, received) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(observe(
            move |kind, data| {
                captured.lock().unwrap().push((kind.to_owned(), data));
                Ok(())
            },
            async {
                reasoning("a", "first")?;
                reasoning("a", " tail")?;
                tokio::spawn(async { reasoning("a", "unrelated") }).await??;
                let _ = ready.send(());
                std::future::pending::<Result<()>>().await
            },
        ));
        received.await.unwrap();
        task.abort();
        let _ = task.await;
        let events = events.lock().unwrap();
        let full = events
            .iter()
            .find(|(k, _)| k == "reasoning_message")
            .unwrap();
        assert_eq!(full.1["text"], "first tail");
    }
}
