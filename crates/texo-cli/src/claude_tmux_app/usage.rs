//! Local usage snapshots shared by Claude panels. No HTTP, credential-store
//! access, token renewal, terminal input or changes to Claude's configuration.
use super::*;
use sha2::{Digest, Sha256};

const FILE_INTERVAL: Duration = Duration::from_secs(2);
const MAX_SNAPSHOT_BYTES: u64 = 512 * 1024;
const CLAUDE_CACHE_MAX_AGE_MS: u64 = 60 * 60 * 1000;
const AUTH_SELECTORS: &[&str] = &[
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_SECURESTORAGE_CONFIG_DIR",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_BASE_URL",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
];

/// Automatic continuation uses the same fresh, complete quota gate as delegation.
/// Reading the shared snapshot never launches Claude or refreshes credentials.
pub(crate) async fn recovery_problem() -> Option<&'static str> {
    let mut monitor = Monitor::default();
    let mut snapshot = Value::Null;
    for _ in 0..10 {
        if let Some(value) = monitor.poll().await {
            snapshot = value;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    texo_proto::teams::claude_quota_reason(&snapshot, texo_proto::now_millis() / 1000).map(|reason| {
        match reason {
            "claude_quota_stop_line" => {
                "Conversation restored; Claude quota reached the automatic continuation stop threshold. Wait for reset before continuing"
            }
            "claude_quota_stale" => "Conversation restored; Claude quota information has expired. Refresh and verify before continuing",
            _ => "Conversation restored; complete Claude quota information is unavailable. Verify before continuing",
        }
    })
}

mod probe;
pub(crate) use probe::routing_quota;

pub(crate) fn subscription_auth(cwd: &Path) -> bool {
    !auth_overridden(&crate::claude_costs::config_dir(), cwd)
}

mod shared;

/// Each panel only observes its subscription's in-memory latest value. The
/// shared service elects one file reader across independent panel processes.
#[derive(Default)]
pub(crate) struct Monitor {
    client: Option<shared::Client>,
    last: Option<Value>,
    refresh: bool,
    #[cfg(test)]
    _isolated: Option<tempfile::TempDir>,
}

impl Monitor {
    #[cfg(test)]
    pub(crate) fn isolated() -> Self {
        let temp = tempfile::Builder::new()
            .prefix("cu-")
            .tempdir_in("/tmp")
            .unwrap();
        let client = shared::Client::start(shared::Spec::isolated(temp.path()));
        Self {
            client: Some(client),
            last: None,
            refresh: false,
            _isolated: Some(temp),
        }
    }

    pub fn refresh(&mut self) {
        self.refresh = true;
    }

    pub async fn next(&mut self) -> Value {
        self.client().next().await
    }

    fn client(&mut self) -> &mut shared::Client {
        let client = self
            .client
            .get_or_insert_with(|| shared::Client::start(shared::Spec::current()));
        if std::mem::take(&mut self.refresh) {
            client.refresh();
        }
        client
    }

    pub async fn poll(&mut self) -> Option<Value> {
        let value = self.client().latest()?;
        if self.last.as_ref() == Some(&value) {
            return None;
        }
        self.last = Some(value.clone());
        Some(value)
    }
}

/// Only the elected reader owns this file-backed source.
#[derive(Default)]
struct Source {
    last: Option<Value>,
    path: Option<PathBuf>,
}

impl Source {
    async fn load(
        &mut self,
        config: &Path,
        metadata_path: &Path,
        root: &Path,
        native_allowed: bool,
    ) -> Value {
        let metadata = read_json(metadata_path).await.ok().flatten();
        if native_allowed
            && metadata
                .as_ref()
                .and_then(|m| m["oauthAccount"]["accountUuid"].as_str())
                .is_none_or(str::is_empty)
        {
            return empty();
        }
        let path = cache_path_for(config, root, metadata.as_ref());
        let native = native_allowed
            .then(|| {
                metadata
                    .as_ref()
                    .and_then(|value| claude_snapshot(value, wall_time_ms()))
            })
            .flatten();
        self.load_at(&path, native).await
    }

    async fn load_at(&mut self, path: &Path, native: Option<Value>) -> Value {
        if self.path.as_deref() != Some(path) {
            self.path = Some(path.to_owned());
            self.last = None;
        }
        let mut value = match read_snapshot(path).await {
            Ok(value) => value.unwrap_or_else(empty),
            Err(_) => {
                let mut value = self.last.clone().unwrap_or_else(empty);
                value["message"] = json!("Local quota records are temporarily unreadable; keeping previous results");
                value
            }
        };
        if let Some(native) = native {
            let native_newer = native["checked_at"].as_u64() >= value["checked_at"].as_u64();
            let (mut latest, older) = if native_newer {
                (native, value)
            } else {
                (value, native)
            };
            // Stream events can omit model-specific limits. Never let a sparse
            // event erase a known window or give that window a newer timestamp.
            for row in older["windows"].as_array().into_iter().flatten() {
                let carry_stop = row["utilization"].as_f64().is_some_and(|u| u >= 0.6)
                    && texo_proto::teams::quota_reset_seconds(&row["resets_at"])
                        .is_some_and(|end| end > wall_time_ms() / 1000);
                let Some(rows) = latest["windows"].as_array_mut() else {
                    break;
                };
                match rows.iter_mut().find(|w| w["id"] == row["id"]) {
                    Some(current)
                        if carry_stop
                            && current["utilization"].as_f64().is_some_and(|u| u < 0.6) =>
                    {
                        *current = row.clone();
                    }
                    None if carry_stop
                        || !native_newer
                            && row["id"]
                                .as_str()
                                .is_some_and(|s| s.starts_with("seven_day_")) =>
                    {
                        rows.push(row.clone());
                    }
                    _ => continue,
                }
                latest["checked_at"] = json!(
                    latest["checked_at"]
                        .as_u64()
                        .zip(older["checked_at"].as_u64())
                        .map(|(a, b)| a.min(b))
                );
            }
            value = latest;
        }
        self.last = Some(value.clone());
        value
    }
}

fn empty() -> Value {
    json!({"replace":true,"supported":true,"loading":false,"source":"local",
        "windows":[],"message":"No plan quota data yet; open /usage in Claude to synchronize the results here"})
}

/// Retain only usage fields, never arbitrary event payloads or credentials.
fn snapshot(value: &Value) -> Option<Value> {
    let windows: Vec<_> = value["windows"]
        .as_array()?
        .iter()
        .filter_map(|window| {
            let id = window["id"].as_str().filter(|s| !s.is_empty())?;
            let utilization = window["utilization"]
                .as_f64()
                .filter(|n| n.is_finite() && *n >= 0.0)?;
            let reset = match &window["resets_at"] {
                value @ (Value::Number(_) | Value::String(_)) => value.clone(),
                _ => Value::Null,
            };
            Some(
                json!({"id":id,"label":window["label"].as_str().unwrap_or(id),
            "utilization":utilization,"resets_at":reset}),
            )
        })
        .collect();
    if windows.is_empty() {
        return None;
    }
    let mut result =
        json!({"replace":true,"supported":true,"loading":false,"source":"local","windows":windows});
    if value["checked_at"].is_number() {
        result["checked_at"] = value["checked_at"].clone();
    }
    if let Some(plan) = value["plan"].as_str() {
        result["plan"] = json!(plan);
    }
    Some(result)
}

async fn read_snapshot(path: &Path) -> Result<Option<Value>> {
    // Accept the old ctx cache wrapper without retaining its HTTP errors or
    // retry schedule, or ever invoking its former network refresh path.
    Ok(read_json(path)
        .await?
        .and_then(|value| snapshot(value.get("snapshot").unwrap_or(&value))))
}

async fn read_json(path: &Path) -> Result<Option<Value>> {
    let file = match tokio::fs::File::open(path).await {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let mut bytes = Vec::new();
    file.take(MAX_SNAPSHOT_BYTES + 1)
        .read_to_end(&mut bytes)
        .await?;
    if bytes.len() as u64 > MAX_SNAPSHOT_BYTES {
        bail!("Local usage record is too large");
    }
    Ok(Some(serde_json::from_slice(&bytes)?))
}

fn metadata_path(config: &Path) -> PathBuf {
    if std::env::var_os("CLAUDE_CONFIG_DIR").is_some() {
        config.join(".claude.json")
    } else {
        config.parent().unwrap_or(config).join(".claude.json")
    }
}

fn wall_time_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}

fn auth_overridden(config: &Path, cwd: &Path) -> bool {
    if AUTH_SELECTORS
        .iter()
        .any(|key| std::env::var(key).is_ok_and(|value| !value.is_empty() && value != "0"))
    {
        return true;
    }
    [
        config.join("settings.json"),
        cwd.join(".claude/settings.json"),
        cwd.join(".claude/settings.local.json"),
    ]
    .iter()
    .any(|path| {
        std::fs::read(path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
            .is_some_and(|settings| settings_override_auth(&settings))
    })
}

fn settings_override_auth(settings: &Value) -> bool {
    settings["apiKeyHelper"]
        .as_str()
        .is_some_and(|s| !s.is_empty())
        || AUTH_SELECTORS.iter().any(|key| {
            settings["env"][key]
                .as_str()
                .is_some_and(|s| !s.is_empty() && s != "0")
        })
}

// The native CLI stores endpoint percentages (0..100), unlike stream events
// (fractions). Mirror its account check and one-hour cache lifetime.
fn claude_snapshot(metadata: &Value, now_ms: u64) -> Option<Value> {
    let account = metadata["oauthAccount"]["accountUuid"]
        .as_str()
        .filter(|s| !s.is_empty())?;
    let cached = &metadata["cachedUsageUtilization"];
    if cached["accountUuid"].as_str() != Some(account) {
        return None;
    }
    let fetched = cached["fetchedAtMs"].as_u64()?;
    if now_ms.checked_sub(fetched)? > CLAUDE_CACHE_MAX_AGE_MS {
        return None;
    }
    // An unreadable latest measurement must supersede an older usable one.
    Some(
        native_windows(&cached["utilization"], fetched / 1000)
            .unwrap_or_else(|| json!({"replace":true,"windows":[],"checked_at":fetched / 1000})),
    )
}

/// Native /usage reports percentages. Retain every weekly model window,
/// including the newer limits[] and SDK model_scoped representations.
fn native_windows(limits: &Value, checked: u64) -> Option<Value> {
    let mut windows = BTreeMap::new();
    let mut add = |id: &str, label: &str, percent: &Value, reset: &Value| -> Option<()> {
        let used = percent.as_f64().filter(|n| (0.0..=100.0).contains(n))?;
        let row = json!({"id":id,"label":label,"utilization":used/100.0,"resets_at":reset});
        if let Some(old) = windows.insert(id.to_owned(), row.clone()) {
            if old != row {
                return None;
            }
        }
        Some(())
    };
    for (id, row) in limits.as_object()? {
        if id == "five_hour" || id == "seven_day" || id.starts_with("seven_day_") {
            if row.is_null() || id == "seven_day_breakdown" {
                continue;
            }
            if row.get("utilization")?.is_null() {
                continue;
            }
            let label = match id.as_str() {
                "five_hour" => "5-hour quota",
                "seven_day" => "Weekly · All models",
                "seven_day_sonnet" => "Weekly · Sonnet",
                "seven_day_opus" => "Weekly · Opus",
                "seven_day_oauth_apps" => "Weekly · OAuth apps",
                _ => id,
            };
            add(id, label, &row["utilization"], row.get("resets_at")?)?;
        }
    }
    if !limits["limits"].is_null() {
        for row in limits["limits"].as_array()? {
            match row["kind"].as_str()? {
                "session" => add(
                    "five_hour",
                    "5-hour quota",
                    &row["percent"],
                    &row["resets_at"],
                )?,
                "weekly_all" => add(
                    "seven_day",
                    "Weekly · All models",
                    &row["percent"],
                    &row["resets_at"],
                )?,
                "weekly_scoped" => {
                    let model = &row["scope"]["model"];
                    let label = model["display_name"]
                        .as_str()
                        .or_else(|| model["id"].as_str())?;
                    add(
                        &format!("seven_day_model_{label}"),
                        label,
                        &row["percent"],
                        &row["resets_at"],
                    )?;
                }
                _ => return None,
            }
        }
    }
    if !limits["model_scoped"].is_null() {
        for row in limits["model_scoped"].as_array()? {
            let label = row["display_name"].as_str()?;
            add(
                &format!("seven_day_model_{label}"),
                label,
                &row["utilization"],
                &row["resets_at"],
            )?;
        }
    }
    snapshot(&json!({"windows":windows.into_values().collect::<Vec<_>>(),"checked_at":checked}))
}

/// Observe an already open native usage page. Never open it or send terminal
/// input here. Require the settings heading, its dismiss footer and known rows;
/// percentages in assistant prose, cost summaries and other tabs are not quota.
pub(super) fn screen_snapshot(screen: &str) -> Option<Value> {
    let rows: Vec<_> = screen.lines().map(str::trim).collect();
    let header = rows.iter().rposition(|row| {
        row.split_whitespace()
            .eq(["Settings", "Status", "Config", "Usage", "Stats"])
    })?;
    let body = &rows[header + 1..];
    if !body
        .iter()
        .any(|row| row.starts_with("Esc to cancel") || row.starts_with("Esc to close"))
        || body
            .iter()
            .any(|row| row.starts_with('❯') || row.starts_with('>'))
    {
        return None;
    }
    let mut current = None;
    let mut windows = Vec::new();
    for row in body {
        current = match *row {
            "Current session" => Some(("five_hour", "5-hour quota")),
            "Current week (all models)" => Some(("seven_day", "Weekly · All models")),
            "Current week (Sonnet only)" => Some(("seven_day_sonnet", "Weekly · Sonnet")),
            "Current week (Opus only)" => Some(("seven_day_opus", "Weekly · Opus")),
            _ => current,
        };
        if row.starts_with("Current ") || *row == "Extra usage" {
            if !matches!(
                *row,
                "Current session"
                    | "Current week (all models)"
                    | "Current week (Sonnet only)"
                    | "Current week (Opus only)"
            ) {
                current = None;
            }
            continue;
        }
        let Some((id, label)) = current else { continue };
        let Some((left, right)) = row.split_once("% used") else {
            continue;
        };
        if !right.trim().is_empty() {
            continue;
        }
        let Some(start) = left.find(|c: char| c.is_ascii_digit()) else {
            continue;
        };
        if !left[..start].chars().all(|c| {
            c.is_whitespace()
                || matches!(
                    c,
                    '█' | '░'
                        | '▓'
                        | '▒'
                        | '▏'
                        | '▎'
                        | '▍'
                        | '▌'
                        | '▋'
                        | '▊'
                        | '▉'
                        | '['
                        | ']'
                        | '|'
                        | '━'
                        | '─'
                )
        }) {
            continue;
        }
        let Some(percent) = left[start..]
            .trim()
            .parse::<f64>()
            .ok()
            .filter(|n| n.is_finite() && (0.0..=100.0).contains(n))
        else {
            continue;
        };
        windows.push(json!({"id":id,"label":label,"utilization":percent / 100.0}));
        current = None;
    }
    snapshot(&json!({"windows":windows}))
}

fn cache_path_for(config: &Path, root: &Path, metadata: Option<&Value>) -> PathBuf {
    let mut hash = Sha256::new();
    hash.update(config.as_os_str().as_encoded_bytes());
    if let Some(value) = metadata {
        for key in ["accountUuid", "organizationUuid"] {
            hash.update(value["oauthAccount"][key].as_str().unwrap_or_default());
            hash.update([0]);
        }
    }
    // Hash inherited selectors to isolate distinct accounts/providers. Do not
    // read credential files, invoke auth helpers, or access the keychain.
    for key in AUTH_SELECTORS {
        if let Some(value) = std::env::var_os(key) {
            hash.update(key);
            hash.update(value.as_encoded_bytes());
        }
    }
    root.join("cache/claude-usage")
        .join(format!("{:x}.json", hash.finalize()))
}

/// Share quota already reported by Claude's ordinary event stream. Never ask
/// Claude for more data; panes with no existing record show unavailable.
pub(crate) async fn publish(value: &Value) -> Result<Value> {
    let Some(value) = snapshot(value) else {
        return Ok(empty());
    };
    let config = crate::claude_costs::config_dir();
    let root = texo_proto::paths::root();
    let metadata = read_json(&metadata_path(&config)).await?;
    let subscription = subscription_auth(&std::env::current_dir()?);
    if subscription
        && metadata
            .as_ref()
            .and_then(|m| m["oauthAccount"]["accountUuid"].as_str())
            .is_none_or(str::is_empty)
    {
        return Ok(empty());
    }
    let path = cache_path_for(&config, &root, metadata.as_ref());
    let dest = path.clone();
    tokio::task::spawn_blocking(move || publish_at(&dest, value)).await??;
    let native = subscription
        .then(|| claude_snapshot(metadata.as_ref()?, wall_time_ms()))
        .flatten();
    Ok(Source::default().load_at(&path, native).await)
}

fn publish_at(path: &Path, mut value: Value) -> Result<()> {
    private_dir(path.parent().context("Usage cache directory")?)?;
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(path.with_extension("lock"))?;
    rustix::fs::flock(&lock, rustix::fs::FlockOperation::LockExclusive)?;
    let previous = std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|value| snapshot(value.get("snapshot").unwrap_or(&value)));
    let mut windows: BTreeMap<String, Value> = BTreeMap::new();
    for source in previous.iter().chain(std::iter::once(&value)) {
        for window in source["windows"].as_array().into_iter().flatten() {
            if let Some(id) = window["id"].as_str() {
                let mut window = window.clone();
                if let Some(previous) = windows.get(id) {
                    if window["label"] == id {
                        window["label"] = previous["label"].clone();
                    }
                }
                windows.insert(id.to_owned(), window);
            }
        }
    }
    if windows.len() > value["windows"].as_array().map_or(0, Vec::len) {
        value["checked_at"] = json!(
            value["checked_at"]
                .as_u64()
                .zip(previous.as_ref().and_then(|v| v["checked_at"].as_u64()))
                .map(|(a, b)| a.min(b))
        );
    }
    if value.get("plan").is_none() {
        if let Some(plan) = previous.as_ref().and_then(|v| v.get("plan")) {
            value["plan"] = plan.clone();
        }
    }
    value["windows"] = json!(windows.into_values().collect::<Vec<_>>());
    write_json(path, &value)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quota(id: &str, utilization: f64, checked: u64) -> Value {
        json!({"windows":[{"id":id,"utilization":utilization}],"checked_at":checked})
    }

    fn native_json() -> Value {
        json!({"oauthAccount":{"accountUuid":"account-a"},
            "cachedUsageUtilization":{"accountUuid":"account-a","fetchedAtMs":200_000,
                "utilization":{"five_hour":{"utilization":43,"resets_at":"2026-10-24T20:00:00Z"},
                    "seven_day":{"utilization":0,"resets_at":null},"seven_day_opus":{"utilization":null},
                    "seven_day_sonnet":null}},"accessToken":"not usage"})
    }

    #[test]
    fn native_claude_json_is_account_bound_and_uses_percentage_units() {
        let raw = native_json();
        let value = claude_snapshot(&raw, 200_000).unwrap();
        assert_eq!(value["checked_at"], 200);
        assert_eq!(value["windows"].as_array().unwrap().len(), 2);
        assert_eq!(value["windows"][0]["utilization"], 0.43);
        assert_eq!(value["windows"][0]["resets_at"], "2026-10-24T20:00:00Z");
        assert_eq!(value["windows"][1]["utilization"], 0.0);
        assert!(!value.to_string().contains("account-a"));
        assert!(!value.to_string().contains("accessToken"));
        assert!(claude_snapshot(&raw, 199_999).is_none());
        assert!(claude_snapshot(&raw, 200_001 + CLAUDE_CACHE_MAX_AGE_MS).is_none());
        for change in [json!("account-b"), Value::Null, json!("")] {
            let mut raw = raw.clone();
            raw["oauthAccount"]["accountUuid"] = change;
            assert!(claude_snapshot(&raw, 200_000).is_none());
        }
        assert!(
            claude_snapshot(&json!({"message":{"usage":{"input_tokens":100}}}), 200_000).is_none()
        );
    }

    #[test]
    fn provider_settings_do_not_reuse_the_login_accounts_native_cache() {
        for settings in [
            json!({"apiKeyHelper":"user-helper"}),
            json!({"env":{"ANTHROPIC_AUTH_TOKEN":"fixture-token"}}),
            json!({"env":{"CLAUDE_CODE_USE_VERTEX":"1"}}),
        ] {
            assert!(settings_override_auth(&settings));
        }
        assert!(!settings_override_auth(
            &json!({"model":"opus","env":{"CLAUDE_CODE_USE_VERTEX":"0"}})
        ));
        let root = Path::new("/texo");
        let config = Path::new("/claude");
        let a = native_json();
        let mut b = a.clone();
        b["oauthAccount"]["accountUuid"] = json!("account-b");
        assert_ne!(
            cache_path_for(config, root, Some(&a)),
            cache_path_for(config, root, Some(&b))
        );
    }

    #[tokio::test]
    async fn native_json_fills_an_empty_cache_and_newer_stream_data_wins() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("usage.json");
        let native = claude_snapshot(&native_json(), 200_000).unwrap();
        let mut monitor = Source::default();
        let first = monitor.load_at(&path, Some(native.clone())).await;
        assert_eq!(first, native);
        assert!(
            !path.exists(),
            "reading native JSON does not modify Claude or ctx files"
        );
        publish_at(&path, snapshot(&quota("five_hour", 0.2, 100)).unwrap()).unwrap();
        assert_eq!(monitor.load_at(&path, Some(native.clone())).await, native);
        publish_at(&path, snapshot(&quota("five_hour", 0.5, 201)).unwrap()).unwrap();
        let latest = monitor.load_at(&path, Some(native)).await;
        assert_eq!(latest["checked_at"], 201);
        assert_eq!(latest["windows"][0]["utilization"], 0.5);
    }

    #[tokio::test]
    async fn a_sparse_update_cannot_hide_a_known_stop_or_refresh_omitted_windows() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cache");
        let time = wall_time_ms() / 1000;
        let mut native = json!({"checked_at":time-2,"windows":[
            {"id":"five_hour","utilization":0.06,"resets_at":time+500},
            {"id":"seven_day","utilization":0.28,"resets_at":time+600},
            {"id":"seven_day_model_Fable","utilization":0.6,"resets_at":time+600}]});
        let mut stream = native.clone();
        stream["checked_at"] = json!(time);
        stream["windows"].as_array_mut().unwrap().pop();
        publish_at(&path, stream).unwrap();
        let mut source = Source::default();
        let observed = source.load_at(&path, Some(native.clone())).await;
        assert_eq!(observed["checked_at"], time - 2);
        assert_eq!(
            texo_proto::teams::claude_quota_reason(&observed, time),
            Some("claude_quota_stop_line")
        );
        // A freshly read native record must not hide a conflicting, still
        // unreset stream stop just because its other windows were older.
        native["checked_at"] = json!(time);
        native["windows"].as_array_mut().unwrap().pop();
        let mut high = native.clone();
        high["checked_at"] = json!(time - 2);
        high["windows"][0]["utilization"] = json!(0.7);
        publish_at(&path, high).unwrap();
        let observed = source.load_at(&path, Some(native)).await;
        assert_eq!(
            texo_proto::teams::claude_quota_reason(&observed, time),
            Some("claude_quota_stop_line")
        );
    }

    #[test]
    fn open_usage_pages_supply_only_known_quota_rows() {
        let page = "Settings  Status  Config  Usage  Stats\nSession\nTotal cost: $0.62\nPrompt cache: 97% of input tokens from cache\nCurrent session\n████░░ 43% used\nResets 4:59pm\nCurrent week (all models)\n15.5% used\nCurrent week (Sonnet only)\n0% used\nExtra usage\n22% used\nEsc to cancel";
        let value = screen_snapshot(page).unwrap();
        let windows = value["windows"].as_array().unwrap();
        assert_eq!(windows.len(), 3);
        assert_eq!(windows[0]["utilization"], 0.43);
        assert_eq!(windows[1]["utilization"], 0.155);
        assert_eq!(windows[2]["utilization"], 0.0);
        for page in [
            "Current session\n43% used\nEsc to cancel",
            "Settings Status Config Usage Stats\nLoading usage…\nEsc to cancel",
            "Settings Status Config Usage Stats\nCurrent session\n-1% used\nEsc to cancel",
            "Settings Status Config Usage Stats\nCurrent session\n143% used\nEsc to cancel",
            "Settings Status Config Usage Stats\nCurrent session\n43% used\nEsc to cancel\n❯ ",
        ] {
            assert!(screen_snapshot(page).is_none(), "{page}");
        }
    }

    #[tokio::test]
    async fn sessions_share_only_quota_while_missing_files_never_become_zero_usage() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("usage.json");
        let mut a = Source::default();
        let mut b = Source::default();
        assert_eq!(a.load_at(&path, None).await["windows"], json!([]));
        assert!(
            !path.exists(),
            "reading missing quota creates no file or process"
        );
        let mut initial = snapshot(&quota("five_hour", 0.43, 123)).unwrap();
        initial["windows"][0]["label"] = json!("5-hour quota");
        initial["windows"][0]["resets_at"] = json!(9999);
        publish_at(&path, initial).unwrap();
        let first = a.load_at(&path, None).await;
        assert_eq!(b.load_at(&path, None).await, first);
        assert_eq!(first["checked_at"], 123);
        publish_at(&path, snapshot(&quota("seven_day", 0.2, 124)).unwrap()).unwrap();
        let update = a.load_at(&path, None).await;
        assert_eq!(update["windows"].as_array().unwrap().len(), 2);
        assert_eq!(b.load_at(&path, None).await, update);
        publish_at(&path, snapshot(&quota("five_hour", 0.44, 125)).unwrap()).unwrap();
        let sparse = a.load_at(&path, None).await;
        assert_eq!(sparse["windows"][0]["label"], "5-hour quota");
        assert!(sparse["windows"][0]["resets_at"].is_null());
        assert_eq!(sparse["checked_at"], 123);
    }

    #[tokio::test]
    async fn transcript_token_updates_are_session_local_and_do_not_write_shared_quota() {
        let temp = tempfile::tempdir().unwrap();
        let sink = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(temp.path(), sink.clone()).await;
        let record = json!({"type":"assistant","uuid":"tokens","sessionId":bridge.record.session_id,
            "message":{"usage":{"input_tokens":100,"output_tokens":5,"cache_read_input_tokens":20,"cache_creation_input_tokens":30},"content":[]}});
        bridge.observe_record(&record).await.unwrap();
        assert!(
            bridge.usage.client.is_none(),
            "tokens do not connect or refresh the shared quota reader"
        );
        let mut other = record.clone();
        other["sessionId"] = json!("another-session");
        other["uuid"] = json!("other-tokens");
        other["message"]["usage"]["input_tokens"] = json!(900);
        bridge.observe_record(&other).await.unwrap();
        assert!(
            bridge.usage.client.is_none(),
            "tokens do not connect or refresh the shared quota reader"
        );
        let records: Vec<Value> = sink
            .lock()
            .unwrap()
            .iter()
            .map(|line| serde_json::from_str(line).unwrap())
            .filter(|value: &Value| value["type"] == "context_usage")
            .collect();
        assert_eq!(records.len(), 1);
        assert_eq!(records[0]["used_tokens"], 150);
        assert!(!temp.path().join("cache").exists());
        assert!(
            !bridge.pane.bin.exists(),
            "observing tokens does not interact with Claude"
        );
    }

    #[tokio::test]
    async fn malformed_records_preserve_old_time_and_another_account_never_inherits_it() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("account-a.json");
        publish_at(&path, snapshot(&quota("five_hour", 0.7, 123)).unwrap()).unwrap();
        let mut monitor = Source::default();
        monitor.load_at(&path, None).await;
        std::fs::write(&path, "{partial").unwrap();
        let stale = monitor.load_at(&path, None).await;
        assert_eq!(stale["checked_at"], 123);
        assert_eq!(stale["windows"][0]["utilization"], 0.7);
        let other = monitor
            .load_at(&temp.path().join("account-b.json"), None)
            .await;
        assert_eq!(other["windows"], json!([]));
        assert!(other.get("checked_at").is_none());
    }

    #[tokio::test]
    async fn old_json_cache_is_read_without_http_or_credential_metadata() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("usage.json");
        let mut value = quota("five_hour", 0.0, 123);
        value["accessToken"] = json!("never persist this");
        value["message"] = json!("old network failure");
        write_json(&path, &json!({"snapshot":value,"retry_at":9999999999u64})).unwrap();
        let local = read_snapshot(&path).await.unwrap().unwrap();
        assert_eq!(local["windows"][0]["utilization"], 0.0);
        assert!(local.get("message").is_none());
        publish_at(&path, snapshot(&quota("seven_day", 0.1, 124)).unwrap()).unwrap();
        let raw = std::fs::read_to_string(path).unwrap();
        assert!(!raw.contains("accessToken"));
        assert!(!raw.contains("retry_at"));
    }
}
