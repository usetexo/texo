//! Conversation data with a disposable in-memory fingerprint cache. The wire
//! and stored representation remains an ordinary array of complete messages.
use crate::protocol::Message;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    hash::{Hash, Hasher},
    ops::{Deref, DerefMut},
    sync::Mutex,
};

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(transparent)]
pub struct MessageHistory {
    values: Vec<Message>,
    #[serde(skip)]
    fingerprints: Mutex<Vec<[u8; 32]>>,
}

struct Fingerprint(Sha256);
impl Hasher for Fingerprint {
    fn write(&mut self, bytes: &[u8]) { self.0.update(bytes); }
    fn finish(&self) -> u64 {
        u64::from_le_bytes(self.0.clone().finalize()[..8].try_into().unwrap())
    }
}
fn fingerprint(message: &Message) -> [u8; 32] {
    let mut hash = Fingerprint(Sha256::new());
    message.hash(&mut hash);
    hash.0.finalize().into()
}

impl MessageHistory {
    pub fn fingerprints(&self) -> Vec<[u8; 32]> {
        let mut saved = self.fingerprints.lock().unwrap_or_else(|e| e.into_inner());
        let start = saved.len();
        saved.extend(self.values[start..].iter().map(fingerprint));
        saved.clone()
    }

    pub fn push(&mut self, message: Message) { self.values.push(message); }
    pub fn truncate(&mut self, length: usize) {
        self.values.truncate(length);
        self.fingerprints.get_mut().unwrap_or_else(|e| e.into_inner()).truncate(self.values.len());
    }
    pub fn clear(&mut self) { self.truncate(0); }
    pub fn pop(&mut self) -> Option<Message> {
        let message = self.values.pop();
        self.fingerprints.get_mut().unwrap_or_else(|e| e.into_inner()).truncate(self.values.len());
        message
    }
}

impl AsRef<[Message]> for MessageHistory {
    fn as_ref(&self) -> &[Message] { &self.values }
}
impl Extend<Message> for MessageHistory {
    fn extend<T: IntoIterator<Item = Message>>(&mut self, messages: T) {
        self.values.extend(messages);
    }
}

impl Deref for MessageHistory {
    type Target = Vec<Message>;
    fn deref(&self) -> &Self::Target { &self.values }
}
impl DerefMut for MessageHistory {
    // Arbitrary indexed/range edits and helpers receiving &mut Vec or a slice
    // invalidate before they receive access. Appending can retain the prefix.
    fn deref_mut(&mut self) -> &mut Self::Target {
        self.fingerprints.get_mut().unwrap_or_else(|e| e.into_inner()).clear();
        &mut self.values
    }
}
impl Clone for MessageHistory {
    fn clone(&self) -> Self { self.values.clone().into() }
}
impl From<Vec<Message>> for MessageHistory {
    fn from(values: Vec<Message>) -> Self { Self { values, fingerprints: Mutex::default() } }
}
impl FromIterator<Message> for MessageHistory {
    fn from_iter<T: IntoIterator<Item = Message>>(iter: T) -> Self {
        iter.into_iter().collect::<Vec<_>>().into()
    }
}
impl IntoIterator for MessageHistory {
    type Item = Message;
    type IntoIter = std::vec::IntoIter<Message>;
    fn into_iter(self) -> Self::IntoIter { self.values.into_iter() }
}
impl<'a> IntoIterator for &'a MessageHistory {
    type Item = &'a Message;
    type IntoIter = std::slice::Iter<'a, Message>;
    fn into_iter(self) -> Self::IntoIter { self.values.iter() }
}
impl<'a> IntoIterator for &'a mut MessageHistory {
    type Item = &'a mut Message;
    type IntoIter = std::slice::IterMut<'a, Message>;
    fn into_iter(self) -> Self::IntoIter { self.deref_mut().iter_mut() }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fresh(history: &MessageHistory) -> Vec<[u8; 32]> {
        history.iter().map(fingerprint).collect()
    }
    #[test]
    fn runtime_fact_updates_preserve_the_cached_prefix_including_noop_updates() {
        let mut history: MessageHistory = vec![Message::text("user", "request")].into();
        let first = history.fingerprints();
        let mut facts = crate::runtime_context::Facts::default();
        facts.set("workspace", "current workspace");
        assert_eq!(facts.append_to(&mut history), 1);
        assert_eq!(history.fingerprints.lock().unwrap().len(), 1);
        assert_eq!(history.fingerprints()[0], first[0]);
        assert_eq!(facts.append_to(&mut history), 0);
        assert_eq!(history.fingerprints.lock().unwrap().len(), 2);
        assert_eq!(history.fingerprints(), fresh(&history));
    }
    #[test]
    fn append_truncate_and_mutable_access_never_reuse_stale_fingerprints() {
        let mut history: MessageHistory = vec![Message::text("user", "original")].into();
        let first = history.fingerprints();
        history.push(Message::text("assistant", "reply"));
        assert_eq!(history.fingerprints(), fresh(&history));
        assert_eq!(history.fingerprints()[0], first[0]);
        history.extend([Message::text("user", "next")]);
        assert_eq!(history.fingerprints(), fresh(&history));
        history[0].text.push_str(" edited");
        assert_eq!(history.fingerprints(), fresh(&history));
        assert_ne!(history.fingerprints()[0], first[0]);
        for message in &mut history { message.response_scope = Some("changed".into()); }
        assert_eq!(history.fingerprints(), fresh(&history));
        fn edit_slice(messages: &mut [Message]) { messages[0].text.clear(); }
        edit_slice(&mut history);
        assert_eq!(history.fingerprints(), fresh(&history));
        let mut clone = history.clone();
        clone[0].text.push_str("only clone");
        assert_ne!(history.fingerprints(), clone.fingerprints());
        history.pop();
        history.truncate(1);
        history.push(Message::text("assistant", "replacement"));
        assert_eq!(history.fingerprints(), fresh(&history));
        let raw = serde_json::to_value(&history).unwrap();
        assert!(raw.is_array());
        let mut restored: MessageHistory = serde_json::from_value(raw).unwrap();
        assert_eq!(restored.fingerprints(), history.fingerprints());
        restored.clear();
        assert!(restored.fingerprints().is_empty());
    }
}
