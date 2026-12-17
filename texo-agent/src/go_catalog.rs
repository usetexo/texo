//! Public Go protocol/capacity declarations, independent of inference credentials.
use crate::{config::ProviderKind, context_budget::Limits, provider::Provider};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const SOURCE: &str = "https://models.dev/api.json";
const TTL: u64 = 6 * 60 * 60;
const MAX_CACHE_BYTES: usize = 1024 * 1024;
const MAX_SOURCE_BYTES: usize = 16 * 1024 * 1024;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Model {
    pub protocol: Option<ProviderKind>,
    pub limits: Option<Limits>,
    #[serde(default)]
    pub images: Option<bool>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Catalog {
    version: u32,
    fetched_at: u64,
    /// Last successful Go /models inventory; registry membership is not availability.
    pub available: Vec<String>,
    #[serde(default)]
    endpoint_contexts: BTreeMap<String, Limits>,
    #[serde(default)]
    endpoint_images: BTreeMap<String, bool>,
    pub models: BTreeMap<String, Model>,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn valid_id(id: &str) -> bool {
    !id.trim().is_empty() && id.len() <= 256 && !id.chars().any(char::is_control)
}

fn cache_path(provider: &Provider) -> Option<PathBuf> {
    let base = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))?;
    let official = crate::opencode::official(provider.kind, &provider.base_url);
    let channel = crate::opencode::channel_id(provider.kind);
    let filename = if official {
        format!("{channel}-models.json")
    } else {
        format!(
            "{channel}-{:x}.json",
            Sha256::digest(provider.base_url.as_bytes())
        )
    };
    Some(base.join("texo-agent").join(filename))
}

fn protocol(npm: &str) -> Option<ProviderKind> {
    match npm {
        "@ai-sdk/openai-compatible" => Some(ProviderKind::Openai),
        "@ai-sdk/anthropic" => Some(ProviderKind::Anthropic),
        "@ai-sdk/openai" => Some(ProviderKind::OpenaiResponses),
        _ => None, // A new wire protocol needs an adapter, never a guessed Chat request.
    }
}

impl Catalog {
    #[cfg(test)]
    fn parse(value: &Value) -> Result<Self> {
        Self::parse_channel(value, "opencode-go")
    }
    fn parse_channel(value: &Value, channel: &str) -> Result<Self> {
        let go = &value[channel];
        let default_npm = go["npm"]
            .as_str()
            .context("Public registry has no Go protocol default")?;
        let entries = go["models"]
            .as_object()
            .context("Public registry has no Go model catalog")?;
        if entries.is_empty() || entries.len() > 10_000 {
            bail!("Invalid Go model count");
        }
        let models = entries
            .iter()
            .filter_map(|(id, model)| {
                if !model.is_object()
                    || !valid_id(id)
                    || model["id"].as_str().is_some_and(|reported| reported != id)
                {
                    return None;
                }
                // A per-model declaration overrides the channel's SDK default. In particular,
                // unsupported explicit packages must not fall through to Chat Completions.
                let npm = match model.get("provider").and_then(|p| p.get("npm")) {
                    Some(value) => value.as_str(),
                    None => Some(default_npm),
                };
                Some((
                    id.clone(),
                    Model {
                        protocol: npm.and_then(protocol),
                        limits: Limits::from_metadata(model),
                        images: crate::image_support::from_metadata(model),
                    },
                ))
            })
            .collect::<BTreeMap<_, _>>();
        if models.is_empty() {
            bail!("Public registry has no valid Go models");
        }
        Ok(Self {
            version: 1,
            fetched_at: now(),
            available: vec![],
            endpoint_contexts: BTreeMap::new(),
            endpoint_images: BTreeMap::new(),
            models,
        })
    }

    fn load(path: &Path) -> Result<Self> {
        if std::fs::metadata(path)?.len() > MAX_CACHE_BYTES as u64 {
            bail!("Go model cache exceeds limit");
        }
        let catalog: Self = serde_json::from_slice(&std::fs::read(path)?)?;
        if catalog.version != 1
            || catalog.models.is_empty()
            || catalog.models.len() > 10_000
            || catalog.available.len() > 10_000
            || catalog.available.iter().any(|id| !valid_id(id))
            || catalog.endpoint_contexts.len() > 10_000
            || catalog.endpoint_images.len() > 10_000
            || catalog.endpoint_images.keys().any(|id| !valid_id(id))
            || catalog
                .endpoint_contexts
                .iter()
                .any(|(id, l)| !valid_id(id) || l.validate().is_err())
            || catalog.models.iter().any(|(id, m)| {
                !valid_id(id)
                    || m.protocol.is_some_and(ProviderKind::is_opencode)
                    || m.limits.as_ref().is_some_and(|l| l.validate().is_err())
            })
        {
            bail!("Invalid Go model cache");
        }
        Ok(catalog)
    }

    fn save(&self, path: &Path) -> Result<()> {
        let bytes = serde_json::to_vec(self)?;
        if bytes.len() > MAX_CACHE_BYTES {
            bail!("Go model cache exceeds limit");
        }
        let parent = path.parent().context("Cache path has no parent")?;
        std::fs::create_dir_all(parent)?;
        let mut file = tempfile::NamedTempFile::new_in(parent)?;
        use std::io::Write;
        file.write_all(&bytes)?;
        file.as_file().sync_all()?;
        file.persist(path)?; // Atomic replacement; a cancelled/failed fetch keeps the old file.
        Ok(())
    }

    pub fn apply(&self, provider: &mut Provider) {
        if !provider.is_opencode() {
            return;
        }
        provider.protocol_catalog = self
            .models
            .iter()
            .map(|(id, m)| (id.clone(), m.protocol))
            .collect();
        for (id, model) in &self.models {
            if let Some(images) = model.images { provider.image_catalog.insert(id.clone(), images); }
            if let Some(limits) = &model.limits {
                provider.context_catalog.insert(id.clone(), limits.clone());
            }
        }
        provider
            .context_catalog
            .extend(self.endpoint_contexts.clone());
        provider.image_catalog.extend(self.endpoint_images.clone());
        if !self.available.is_empty() {
            provider.catalog = self.available.clone();
        }
    }
}

pub fn hydrate(provider: &mut Provider) {
    if provider.is_opencode()
        && let Some(path) = cache_path(provider)
        && let Ok(catalog) = Catalog::load(&path)
    {
        catalog.apply(provider);
    }
}

async fn fetch(provider: &Provider, source: &str) -> Result<Catalog> {
    tokio::time::timeout(Duration::from_secs(8), async {
        // No provider credential/session header and no endpoint URLs taken from registry data.
        let mut response = provider
            .client
            .get(source)
            .send()
            .await?
            .error_for_status()?;
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await? {
            if bytes.len().saturating_add(chunk.len()) > MAX_SOURCE_BYTES {
                bail!("Public registry exceeds 16 MiB");
            }
            bytes.extend_from_slice(&chunk);
        }
        Catalog::parse_channel(&serde_json::from_slice(&bytes)?, crate::opencode::channel_id(provider.kind))
    })
    .await
    .context("Public model registry timed out")?
}

/// Explicit refresh bypasses TTL. New Go inventory IDs also bypass TTL, so a new
/// model does not wait six hours merely because an older catalog was just cached.
pub async fn refresh(
    provider: &Provider,
    force: bool,
    inventory: Option<&[Value]>,
) -> Result<Catalog> {
    refresh_from(
        provider,
        force,
        inventory,
        SOURCE,
        cache_path(provider).as_deref(),
    )
    .await
}

async fn refresh_from(
    provider: &Provider,
    force: bool,
    inventory: Option<&[Value]>,
    source: &str,
    path: Option<&Path>,
) -> Result<Catalog> {
    let available = inventory.map(|items| {
        items
            .iter()
            .filter_map(|m| {
                m["id"]
                    .as_str()
                    .filter(|id| valid_id(id))
                    .map(str::to_owned)
            })
            .collect::<Vec<_>>()
    });
    let cached = path.and_then(|p| Catalog::load(p).ok());
    let fresh = cached.as_ref().is_some_and(|c| {
        now().checked_sub(c.fetched_at).is_some_and(|age| age < TTL)
            && available.as_ref().is_none_or(|ids| {
                ids.iter().all(|id| {
                    c.models.contains_key(id)
                        || c.available.contains(id)
                            && (provider.model_protocols.contains_key(id)
                                || provider.effective_kind_for(id).is_ok())
                })
            })
    });
    let mut catalog = if !force && fresh {
        cached.clone().unwrap()
    } else {
        match fetch(provider, source).await {
            Ok(mut current) => {
                if let Some(previous) = &cached {
                    current.available = previous.available.clone();
                    current.endpoint_contexts = previous.endpoint_contexts.clone();
                    current.endpoint_images = previous.endpoint_images.clone();
                }
                current
            }
            Err(error) => cached
                .context("No cached Go catalog; registry refresh failed")
                .map_err(|_| error)?,
        }
    };
    if let Some(available) = available {
        catalog.available = available;
    }
    if let Some(inventory) = inventory {
        for item in inventory {
            if let Some(id) = item["id"].as_str().filter(|id| valid_id(id))
                && let Some(images) = crate::image_support::from_metadata(item)
            { catalog.endpoint_images.insert(id.into(), images); }
            if let Some(id) = item["id"].as_str().filter(|id| valid_id(id))
                && let Some(limits) = Limits::from_metadata(item)
            {
                catalog.endpoint_contexts.insert(id.into(), limits);
            }
        }
    }
    if let Some(path) = path {
        // A read-only cache directory must not make a usable public catalog unusable.
        let _ = catalog.save(path);
    }
    Ok(catalog)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    fn provider() -> Provider {
        let mut p = Provider::new(
            "private-inference-key".into(),
            "https://opencode.ai/zen/go/v1".into(),
            "brand-new-chat".into(),
        )
        .unwrap();
        p.kind = ProviderKind::OpencodeGo;
        p
    }

    fn registry(window: u64) -> Value {
        json!({
            "other-provider":{"npm":"@ai-sdk/anthropic","models":{"foreign-only":{"limit":{"context":1000000}}}},
            "opencode-go":{"npm":"@ai-sdk/openai-compatible","api":"https://unused.example/never-request-this", "models":{
                "brand-new-chat":{"id":"brand-new-chat","limit":{"context":window,"output":8192}},
                "brand-new-messages":{"provider":{"npm":"@ai-sdk/anthropic"},"limit":{"context":window,"output":8192}},
                "brand-new-responses":{"provider":{"npm":"@ai-sdk/openai"},"limit":{"context":window,"output":8192}},
                "brand-new-unsupported":{"provider":{"npm":"@ai-sdk/google"},"limit":{"context":window,"output":8192}},
                "gpt-6-luna":{"provider":{"npm":"@ai-sdk/future-wire"},"limit":{"context":window,"output":8192}}
            }}
        })
    }

    struct SourceServer {
        task: Option<tokio::task::JoinHandle<String>>,
    }

    impl Drop for SourceServer {
        fn drop(&mut self) {
            if let Some(task) = self.task.take() {
                task.abort();
            }
        }
    }

    impl SourceServer {
        /// Bound mock-server waits so a client failure or cache fallback cannot
        /// leave `listener.accept()` hanging indefinitely.
        async fn await_request(mut self) -> String {
            let mut task = self.task.take().expect("mock registry request already awaited");
            match tokio::time::timeout(Duration::from_secs(5), &mut task).await {
                Ok(result) => result.unwrap(),
                Err(_) => {
                    task.abort();
                    panic!("mock registry server timed out waiting for a connection");
                }
            }
        }
    }

    async fn source(body: String) -> (String, SourceServer) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/registry", listener.local_addr().unwrap());
        let task = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut raw = vec![];
            while !raw.ends_with(b"\r\n\r\n") {
                let mut byte = [0];
                stream.read_exact(&mut byte).await.unwrap();
                raw.push(byte[0]);
            }
            stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
            String::from_utf8(raw).unwrap()
        });
        (url, SourceServer { task: Some(task) })
    }

    #[test]
    fn image_modalities_survive_cache_and_endpoint_declarations_override_registry() {
        let mut value = registry(1_000_000);
        value["opencode-go"]["models"]["brand-new-chat"]["modalities"] = json!({"input":["text"]});
        value["opencode-go"]["models"]["brand-new-messages"]["modalities"] = json!({"input":["text","image"]});
        let mut catalog = Catalog::parse(&value).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("models.json");
        catalog.save(&path).unwrap();
        let mut p = provider();
        Catalog::load(&path).unwrap().apply(&mut p);
        assert_eq!(p.image_support_for("brand-new-chat"), Some(false));
        assert_eq!(p.image_support_for("opencode-go/brand-new-messages"), Some(true));
        assert_eq!(p.image_support_for("brand-new-responses"), None);
        catalog.endpoint_images.insert("brand-new-chat".into(), true);
        catalog.apply(&mut p);
        assert_eq!(p.image_support_for("brand-new-chat"), Some(true));
        // Existing version-1 caches without capability fields remain readable.
        let mut old = serde_json::to_value(&catalog).unwrap();
        old.as_object_mut().unwrap().remove("endpoint_images");
        for model in old["models"].as_object_mut().unwrap().values_mut() { model.as_object_mut().unwrap().remove("images"); }
        std::fs::write(&path, serde_json::to_vec(&old).unwrap()).unwrap();
        assert!(Catalog::load(&path).is_ok());
    }

    #[test]
    fn sdk_declarations_enable_new_names_and_do_not_guess_unsupported_protocols() {
        let catalog = Catalog::parse(&registry(1_000_000)).unwrap();
        let mut p = provider();
        catalog.apply(&mut p);
        assert_eq!(
            p.effective_kind_for("brand-new-chat").unwrap(),
            ProviderKind::Openai
        );
        assert_eq!(
            p.effective_kind_for("opencode-go/brand-new-messages")
                .unwrap(),
            ProviderKind::Anthropic
        );
        assert_eq!(
            p.effective_kind_for("brand-new-responses").unwrap(),
            ProviderKind::OpenaiResponses
        );
        assert_eq!(p.context_limits().unwrap().context_window, 1_000_000);
        assert!(p.effective_kind_for("brand-new-unsupported").is_err());
        assert!(
            p.effective_kind_for("gpt-6-luna").is_err(),
            "explicit unsupported declarations must override the built-in protocol table"
        );
        assert!(!catalog.models.contains_key("foreign-only"));
        assert_eq!(p.base_url, "https://opencode.ai/zen/go/v1");
        p.model_protocols
            .insert("brand-new-responses".into(), ProviderKind::Anthropic);
        assert_eq!(
            p.effective_kind_for("brand-new-responses").unwrap(),
            ProviderKind::Anthropic
        );
        let generic = Provider::new(
            "fixture".into(),
            "https://other.example/v1".into(),
            "brand-new-chat".into(),
        )
        .unwrap();
        let mut generic = generic;
        catalog.apply(&mut generic);
        assert!(generic.context_catalog.is_empty());
    }

    #[tokio::test]
    async fn endpoint_mime_refresh_replaces_cached_image_support_and_survives_restart() {
        let mut value = registry(1_000_000);
        value["opencode-go"]["models"]["brand-new-chat"]["modalities"] = json!({"input":["text","image"]});
        value["opencode-go"]["models"]["brand-new-messages"]["modalities"] = json!({"input":["text","image"]});
        let mut stale = Catalog::parse(&value).unwrap();
        stale.endpoint_images.insert("brand-new-chat".into(), false);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("models.json");
        stale.save(&path).unwrap();
        let mut before = provider();
        Catalog::load(&path).unwrap().apply(&mut before);
        assert_eq!(before.image_support(), Some(false));

        let inventory = vec![
            json!({"id":"brand-new-chat","modalities":{"input":["text","image/jpeg","image/png","image/webp"]}}),
            json!({"id":"brand-new-messages","input_modalities":["text","audio/wav"]}),
        ];
        // A fresh cache still consumes current endpoint capabilities, even with the registry offline.
        refresh_from(&before, false, Some(&inventory), "http://127.0.0.1:1/unavailable", Some(&path))
            .await.unwrap();
        let mut resumed = provider();
        Catalog::load(&path).unwrap().apply(&mut resumed);
        assert_eq!(resumed.image_support(), Some(true));
        assert!(resumed.image_tool_error("view_image").is_none());
        assert!(resumed.image_tool_error("computer").is_none());
        assert_eq!(resumed.image_support_for("brand-new-messages"), Some(false));
        resumed.reject_image_input();
        assert!(resumed.image_tool_error("view_image").is_some(), "actual endpoint rejections must still take precedence");
    }

    #[tokio::test]
    async fn successful_refresh_persists_only_public_declarations_and_restores_them_offline() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("cache/go.json");
        let (url, server) = source(registry(1_000_000).to_string()).await;
        let inventory =
            vec![json!({"id":"brand-new-chat","context_window":128_000,"max_output_tokens":8192})];
        refresh_from(&provider(), true, Some(&inventory), &url, Some(&path))
            .await
            .unwrap();
        let request = server.await_request().await.to_ascii_lowercase();
        assert!(request.starts_with("get /registry "));
        for secret_header in [
            "authorization:",
            "x-api-key:",
            "x-opencode-session:",
            "private-inference-key",
        ] {
            assert!(!request.contains(secret_header));
        }
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(!saved.contains("private-inference-key"));
        assert!(!saved.contains("unused.example"));
        let cache = Catalog::load(&path).unwrap();
        let mut resumed = provider();
        cache.apply(&mut resumed);
        assert_eq!(resumed.catalog, vec!["brand-new-chat"]);
        assert_eq!(resumed.effective_kind().unwrap(), ProviderKind::Openai);
        assert_eq!(
            resumed.context_limits().unwrap().context_window,
            128_000,
            "actual endpoint limits survive restart"
        );
        resumed.context_overrides.insert(
            resumed.model.clone(),
            Limits {
                context_window: 256_000,
                max_output_tokens: Some(8192),
                max_input_tokens: None,
            },
        );
        assert_eq!(resumed.context_limits().unwrap().context_window, 256_000);
    }

    #[tokio::test]
    async fn new_inventory_ids_and_manual_refresh_bypass_a_fresh_cache() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("go.json");
        let mut old = Catalog::parse(&registry(200_000)).unwrap();
        old.available = vec!["brand-new-chat".into()];
        old.models.remove("brand-new-responses");
        old.save(&path).unwrap();
        let (url, server) = source(registry(500_000).to_string()).await;
        let inventory = vec![
            json!({"id":"brand-new-chat"}),
            json!({"id":"brand-new-responses"}),
        ];
        let updated = refresh_from(&provider(), false, Some(&inventory), &url, Some(&path))
            .await
            .unwrap();
        server.await_request().await;
        assert_eq!(
            updated.models["brand-new-responses"].protocol,
            Some(ProviderKind::OpenaiResponses)
        );
        let (url, server) = source(registry(1_000_000).to_string()).await;
        let updated = refresh_from(&provider(), true, Some(&inventory), &url, Some(&path))
            .await
            .unwrap();
        server.await_request().await;
        assert_eq!(
            updated.models["brand-new-chat"]
                .limits
                .as_ref()
                .unwrap()
                .context_window,
            1_000_000
        );
    }

    #[tokio::test]
    async fn fresh_cache_skips_network_and_failed_refresh_keeps_the_last_good_catalog() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("go.json");
        let mut old = Catalog::parse(&registry(500_000)).unwrap();
        old.available = vec!["brand-new-chat".into()];
        old.save(&path).unwrap();
        let inventory = vec![json!({"id":"brand-new-chat"})];
        let cached = refresh_from(
            &provider(),
            false,
            Some(&inventory),
            "not-a-network-url",
            Some(&path),
        )
        .await
        .unwrap();
        assert_eq!(cached.fetched_at, old.fetched_at);
        let original = std::fs::read(&path).unwrap();
        let (url, server) = source("{\"opencode-go\":{\"models\":{}}}".into()).await;
        let fallback = refresh_from(&provider(), true, None, &url, Some(&path))
            .await
            .unwrap();
        server.await_request().await;
        assert_eq!(fallback.fetched_at, old.fetched_at);
        assert_eq!(std::fs::read(&path).unwrap(), original);
        assert!(
            refresh_from(&provider(), true, None, "not-a-network-url", None)
                .await
                .is_err()
        );
    }

    #[test]
    fn corrupt_or_invalid_cached_capacity_is_rejected() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("go.json");
        std::fs::write(&path, b"partial JSON").unwrap();
        assert!(Catalog::load(&path).is_err());
        let mut invalid = Catalog::parse(&registry(200_000)).unwrap();
        invalid
            .models
            .get_mut("brand-new-chat")
            .unwrap()
            .limits
            .as_mut()
            .unwrap()
            .context_window = 0;
        invalid.save(&path).unwrap();
        assert!(Catalog::load(&path).is_err());
    }
}
