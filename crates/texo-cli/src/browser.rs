//! Desktop web sessions and existing identities. Transport stays with the owning App.
use anyhow::{Result, bail, ensure};
use clap::{Args, Subcommand, ValueEnum};
use serde::Serialize;
use serde_json::{Value, json};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Subcommand)]
pub enum Action {
    /// Register existing pages, bind tasks, and acquire/release exclusive environment control
    Environment { #[command(subcommand)] action: EnvironmentAction },
    /// List existing web sessions; pages with ready=false are not loaded implicitly
    Tabs {
        #[arg(long)] session: Option<String>,
        #[command(flatten)] page: Page,
        #[arg(long)] json: bool,
    },
    /// List existing profiles from the running App vault; default is the built-in profile
    Profiles { #[command(flatten)] page: Page, #[arg(long)] json: bool },
    /// Switching profiles recreates the host and reloads the page; old tabs/snapshots become invalid; observe again
    #[command(group(clap::ArgGroup::new("profile_selection").args(["profile", "profile_name"]).required(true)))]
    SetProfile {
        #[command(flatten)] target: ExactTarget,
        #[command(flatten)] profile: ProfileOptions,
        #[arg(long)] json: bool,
    },
    /// Explicitly prepare an existing session (may restore its page); does not create a browser profile
    Connect { #[arg(long)] session: String, #[arg(long)] json: bool },
    /// Read bounded body text, table rows and interactive elements; paginate with offset/limit and limit the root with selector
    Observe {
        #[command(flatten)] target: Target,
        #[command(flatten)] read: Read,
    },
    /// Wait for a selector to become visible in the same document, then observe; navigation or closing cancels the wait
    Wait {
        #[command(flatten)] target: ExactTarget,
        #[arg(long)] snapshot: String,
        #[arg(long)] until: String,
        #[arg(long, default_value_t=5000, value_parser=clap::value_parser!(u64).range(1..=20000))]
        timeout_ms: u64,
        #[command(flatten)] read: Read,
    },
    /// Use references from observe; observe again after page changes. Executes once on the exact tab
    Act {
        #[command(flatten)] target: ExactTarget,
        #[arg(long)] snapshot: String,
        #[arg(long)] kind: Kind,
        #[arg(long)] r#ref: String,
        #[arg(long)] text: Option<String>,
        #[arg(long, default_value_t=0, allow_hyphen_values=true)] x: i32,
        #[arg(long, default_value_t=0, allow_hyphen_values=true)] y: i32,
        #[arg(long)] json: bool,
    },
    /// Navigate an exact tab using a current snapshot; HTTP(S) URLs must not contain credentials
    Navigate {
        #[command(flatten)] target: ExactTarget,
        #[arg(long)] snapshot: String,
        #[arg(long)] url: String,
        #[arg(long)] json: bool,
    },
}
#[derive(Subcommand)]
pub enum EnvironmentAction {
    List { #[arg(long)] json: bool },
    /// Query only the original Web request receipt; retain the original environment/actor or session; no lease acquisition or action replay
    Query {
        #[arg(long, value_parser=parse_request_id)] request: String,
        #[command(flatten)] authority: QueryAuthority,
        #[arg(long)] json: bool,
    },
    Register { #[arg(long)] session: String, #[arg(long)] name: String, #[arg(long)] json: bool },
    Remove { #[arg(long)] environment: String, #[arg(long)] json: bool },
    Bind { #[arg(long)] environment: String, #[arg(long)] actor: String, #[arg(long)] json: bool },
    Unbind { #[arg(long)] actor: String, #[arg(long)] json: bool },
    Acquire {
        #[arg(long)] environment: String, #[arg(long)] actor: String,
        #[arg(long, default_value_t=60, value_parser=clap::value_parser!(u32).range(1..=120))] seconds: u32,
        #[arg(long)] json: bool,
    },
    Release { #[arg(long)] environment: String, #[arg(long)] actor: String,
              #[arg(long)] lease: String, #[arg(long)] json: bool },
    /// Pause and revoke occupancy; resuming requires user approval in the original web environment panel
    Pause { #[arg(long)] environment: String, #[arg(long)] json: bool },
}
#[derive(Args, Serialize)]
pub struct QueryAuthority {
    #[arg(long, conflicts_with_all=["environment","actor"])]
    #[serde(skip_serializing_if="Option::is_none")] session: Option<String>,
    #[arg(long)] #[serde(skip_serializing_if="Option::is_none")] environment: Option<String>,
    #[arg(long)] #[serde(skip_serializing_if="Option::is_none")] actor: Option<String>,
}
pub(crate) fn parse_request_id(value: &str) -> std::result::Result<String, String> {
    let valid = value.len() == 32 && value.bytes().all(|c| c.is_ascii_hexdigit())
        || value.len() == 36 && value.bytes().enumerate().all(|(i,c)| {
            if [8,13,18,23].contains(&i) { c == b'-' } else { c.is_ascii_hexdigit() }
        });
    if valid { Ok(value.to_owned()) } else { Err("Original 32-character request_id or UUID required".to_owned()) }
}
#[derive(Args, Serialize)]
pub struct Page {
    #[arg(long, default_value_t=0, value_parser=clap::value_parser!(u32).range(0..=100000))]
    offset: u32,
    #[arg(long, default_value_t=40, value_parser=clap::value_parser!(u32).range(1..=200))]
    limit: u32,
}
#[derive(Args, Default)]
#[group(id="browser_profile", multiple=false)]
pub struct ProfileOptions {
    /// Existing profile UUID or default (built-in profile); does not create profiles or change defaults
    #[arg(long)]
    profile: Option<String>,
    /// Exact display name; unknown or duplicate names are rejected; use stable UUIDs for automation
    #[arg(long)]
    profile_name: Option<String>,
}
impl ProfileOptions {
    fn selector(&self) -> Result<Option<Value>> {
        ensure!(!(self.profile.is_some() && self.profile_name.is_some()), "Specify only --profile or --profile-name");
        let value = match (&self.profile, &self.profile_name) {
            (Some(id), _) => Some(json!({"id":id})),
            (_, Some(name)) => Some(json!({"name":name})),
            _ => None,
        };
        if let Some(v) = &value {
            let text = v["id"].as_str().or(v["name"].as_str()).unwrap();
            ensure!(!text.is_empty() && text.len() <= 1024, "Profile selector must be 1–1024 bytes");
        }
        Ok(value)
    }
    /// Resolve only through the live identity owner, before reliable creation.
    /// No selection preserves the historical open behavior and needs no App.
    pub fn resolve(&self, remote: Option<&str>) -> Result<Option<String>> {
        let Some(selector) = self.selector()? else { return Ok(None) };
        ensure!(remote.is_none(), "Selecting a browser profile requires the local App; --remote is not supported");
        let result = crate::layout_ops::exchange(&envelope(json!({"action":"resolve-profile","profile":selector}))?, false)?;
        ensure!(result["ok"] == true, "Failed to resolve browser profile (requires a local App with the browser profile API): {}", result["error"]["message"].as_str().unwrap_or("Host does not support the profile API"));
        if result["profile"]["is_default"] == true && result["profile"]["id"] == "default" { return Ok(None) }
        let id = result["profile"]["id"].as_str().ok_or_else(|| anyhow::anyhow!("Host did not return a profile ID"))?;
        ensure!(id.len() == 36 && id.bytes().enumerate().all(|(i, c)| {
            if [8, 13, 18, 23].contains(&i) { c == b'-' } else { c.is_ascii_hexdigit() }
        }), "Host returned an invalid profile ID");
        Ok(Some(id.to_uppercase()))
    }
}
#[derive(Args, Serialize)]
pub struct Target {
    #[arg(long, required_unless_present="environment", conflicts_with="environment")]
    #[serde(skip_serializing_if="Option::is_none")]
    session: Option<String>,
    #[arg(long, requires_all=["actor", "lease"])] #[serde(skip_serializing_if="Option::is_none")] environment: Option<String>,
    #[arg(long, requires="environment")] #[serde(skip_serializing_if="Option::is_none")] actor: Option<String>,
    #[arg(long, requires="environment")] #[serde(skip_serializing_if="Option::is_none")] lease: Option<String>,
    /// Host instance ID from tabs/observe; optional for the first observe
    #[arg(long)] #[serde(skip_serializing_if="Option::is_none")] tab: Option<String>,
}
#[derive(Args, Serialize)]
pub struct ExactTarget {
    #[command(flatten)] #[serde(flatten)] target: EnvironmentTarget,
    #[arg(long)] tab: String,
}
#[derive(Args, Serialize)]
pub struct EnvironmentTarget {
    #[arg(long, required_unless_present="environment", conflicts_with="environment")]
    #[serde(skip_serializing_if="Option::is_none")]
    session: Option<String>,
    #[arg(long, requires_all=["actor", "lease"])] #[serde(skip_serializing_if="Option::is_none")] environment: Option<String>,
    #[arg(long, requires="environment")] #[serde(skip_serializing_if="Option::is_none")] actor: Option<String>,
    #[arg(long, requires="environment")] #[serde(skip_serializing_if="Option::is_none")] lease: Option<String>,
}
#[derive(Args, Serialize)]
pub struct Read {
    #[arg(long)] selector: Option<String>,
    /// Offset for table rows/interactive elements; body text is paginated by max-chars
    #[arg(long, default_value_t=0, value_parser=clap::value_parser!(u32).range(0..=100000))]
    offset: u32,
    #[arg(long, default_value_t=40, value_parser=clap::value_parser!(u32).range(1..=200))]
    limit: u32,
    #[arg(long, default_value_t=12000, value_parser=clap::value_parser!(u32).range(256..=32000))]
    max_chars: u32,
    #[arg(long)] json: bool,
}
#[derive(Clone, ValueEnum, Serialize)]
#[serde(rename_all="snake_case")]
pub enum Kind { Click, Input, Select, Scroll }

fn request(action: Action) -> Result<Value> {
    let v = match action {
        Action::Environment { action } => match action {
            EnvironmentAction::List { .. } => json!({"action":"environment_list"}),
            EnvironmentAction::Query { request, authority, .. } => {
                parse_request_id(&request).map_err(anyhow::Error::msg)?;
                ensure!([authority.session.as_ref(), authority.environment.as_ref(), authority.actor.as_ref()]
                    .into_iter().flatten().all(|v| !v.is_empty() && v.len() <= 512 && !v.contains('\0')), "Original task, environment or web authority is required");
                json!({"action":"environment_query","original_request":request,"authority":authority})
            },
            EnvironmentAction::Register { session, name, .. } => json!({"action":"environment_register","session":session,"name":name}),
            EnvironmentAction::Remove { environment, .. } => json!({"action":"environment_remove","environment":environment}),
            EnvironmentAction::Bind { environment, actor, .. } => json!({"action":"environment_bind","environment":environment,"actor":actor}),
            EnvironmentAction::Unbind { actor, .. } => json!({"action":"environment_unbind","actor":actor}),
            EnvironmentAction::Acquire { environment, actor, seconds, .. } => json!({"action":"environment_acquire","environment":environment,"actor":actor,"seconds":seconds}),
            EnvironmentAction::Release { environment, actor, lease, .. } => json!({"action":"environment_release","environment":environment,"actor":actor,"lease":lease}),
            EnvironmentAction::Pause { environment, .. } => json!({"action":"environment_pause","environment":environment}),
        },
        Action::Tabs { session, page, .. } => json!({"action":"tabs","session":session,"page":page}),
        Action::Profiles { page, .. } => json!({"action":"profiles","page":page}),
        Action::SetProfile { target, profile, .. } => {
            ensure!(target.target.environment.is_none() && target.target.session.as_ref().is_some_and(|s| !s.is_empty()), "Profile switching requires an exact local session; environment access retains its original browser profile");
            let selector = profile.selector()?.ok_or_else(|| anyhow::anyhow!("set-profile requires --profile or --profile-name"))?;
            json!({"action":"set-profile","target":target,"profile":selector})
        },
        Action::Connect { session, .. } => json!({"action":"connect","session":session}),
        Action::Observe { target, read } => json!({"action":"observe","target":target,"read":read}),
        Action::Wait { target, snapshot, until, timeout_ms, read } =>
            json!({"action":"wait","target":target,"snapshot":snapshot,"selector":until,"timeout_ms":timeout_ms,"read":read}),
        Action::Act { target, snapshot, kind, r#ref, text, x, y, .. } => {
            ensure!(text.as_ref().is_none_or(|s| s.len()<=16000), "Input exceeds 16000 bytes");
            json!({"action":"act","target":target,"snapshot":snapshot,"kind":kind,"ref":r#ref,"text":text,"x":x,"y":y})
        }
        Action::Navigate { target, snapshot, url, .. } => {
            let parsed=reqwest::Url::parse(&url)?;
            ensure!(["http","https"].contains(&parsed.scheme()) && parsed.host_str().is_some()
                && parsed.username().is_empty() && parsed.password().is_none(), "An HTTP(S) URL without credentials is required");
            json!({"action":"navigate","target":target,"snapshot":snapshot,"url":url})
        }
    };
    envelope(v)
}
fn envelope(mut v: Value) -> Result<Value> {
    let now=SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis() as u64;
    v["op"]=json!("browser");
    v["request_id"]=json!(format!("{:032x}", rand::random::<u128>()));
    v["expires_ms"]=json!(now+25000);
    Ok(v)
}
pub async fn run(remote: Option<&str>, action: Action, fixed_request: Option<String>) -> Result<()> {
    let prepared = request(action).and_then(|mut value| {
        if let Some(id) = fixed_request {
            value["request_id"] = json!(parse_request_id(&id).map_err(anyhow::Error::msg)?);
        }
        Ok(value)
    });
    let request_id = prepared.as_ref().ok().and_then(|v| v["request_id"].as_str()).map(str::to_owned);
    let result: Result<Value> = (async {
        let request = prepared?;
        if let Some(remote) = remote {
            use texo_proto::broker::{Request, Response};
            let mut local = crate::client::Client::connect().await?;
            let Response::Remotes { remotes } = local.request(Request::ListRemotes).await? else {
                bail!("Cannot query the browser host machine")
            };
            let spec = remotes.into_iter().find(|r| r.spec.name == remote)
                .ok_or_else(|| anyhow::anyhow!("Remote machine not found; run texo remote ls first"))?.spec;
            let host = spec.host.strip_prefix("relay:")
                .ok_or_else(|| anyhow::anyhow!("Remote structured browser access currently requires a same-account connection; run browser commands locally on SSH hosts"))?;
            let (status, body) = crate::relay_client::post_once(host, "/browser/command", &serde_json::to_string(&request)?).await?;
            ensure!(status == 200, "Remote browser API did not complete: HTTP {status}; do not replay the action");
            Ok(serde_json::from_slice(&body)?)
        } else {
            let result = tokio::task::spawn_blocking(move || crate::layout_ops::exchange(&request, false)).await??;
            Ok(result)
        }
    }).await;
    let result = result.unwrap_or_else(|error| json!({"ok":false,"error":{"code":"transport_or_request_error","message":format!("{error:#}")}}));
    println!("{}", output(&result,request_id.as_deref()));
    if result["ok"] != true { bail!("browser request failed; see stdout JSON. If the result is unknown, query with the original request_id and task/environment authority; do not replay") }
    Ok(())
}
fn output(result: &Value, request_id: Option<&str>) -> Value {
    let mut value = json!({"version":1,"result":result});
    if let Some(id) = request_id { value["request_id"] = json!(id); }
    value
}

pub(crate) fn validate_remote(request: &Value) -> Result<()> {
    ensure!(request["op"] == "browser", "browser request is required");
    let action = request["action"].as_str().unwrap_or("");
    if action == "environment_query" {
        ensure!(request.as_object().is_some_and(|v| v.keys().all(|k| ["op","action","request_id","expires_ms","original_request","authority"].contains(&k.as_str()))), "A query cannot include a new page action");
        parse_request_id(request["original_request"].as_str().unwrap_or("")).map_err(anyhow::Error::msg)?;
        let authority = request["authority"].as_object().ok_or_else(|| anyhow::anyhow!("Original request authority is required"))?;
        ensure!(authority.iter().all(|(k,v)| ["environment","actor","session"].contains(&k.as_str()) && v.as_str().is_some_and(|s| !s.is_empty() && s.len() <= 512 && !s.contains('\0')))
            && !(authority.contains_key("session") && (authority.contains_key("environment") || authority.contains_key("actor"))), "Queries only accept the original task, environment or web authority");
        return Ok(());
    }
    ensure!(["environment_list", "environment_register", "environment_remove", "environment_bind",
        "environment_unbind", "environment_acquire", "environment_release", "environment_pause"].contains(&action)
        || (["observe", "wait", "act", "navigate"].contains(&action)
            && request["target"]["environment"].as_str().is_some_and(|s| !s.is_empty())),
        "Remote access only supports registered environments; select an environment and its bound task");
    Ok(())
}
pub(crate) async fn remote_body(body: &[u8]) -> (u16, Vec<u8>) {
    let request_id = (body.len() <= 65536).then(|| serde_json::from_slice::<Value>(body).ok())
        .flatten().and_then(|v| v["request_id"].as_str().and_then(|id| parse_request_id(id).ok()));
    let result: Result<Value> = async {
        ensure!(body.len() <= 65536, "Browser request exceeds 64 KiB");
        let request: Value = serde_json::from_slice(body)?;
        validate_remote(&request)?;
        tokio::task::spawn_blocking(move || crate::layout_ops::exchange(&request, false)).await?
    }.await;
    let mut value = result.unwrap_or_else(|error| json!({"ok":false,"error":{"code":"remote_browser_unavailable","message":format!("{error:#}; action is unverified; query the original request; do not replay")}}));
    if value.get("request_id").is_none() { if let Some(id)=request_id {value["request_id"]=json!(id);} }
    (200, serde_json::to_vec(&value).unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::{Parser, CommandFactory};
    #[test]
    fn browser_help_and_guards() {
        crate::Cli::command().debug_assert();
        assert!(crate::Cli::try_parse_from(["texo","browser","--help"]).err().is_some_and(|e| !e.use_stderr()));
        for args in [
            vec!["texo","browser","act","--session","a","--snapshot","s","--kind","click","--ref","e1"],
            vec!["texo","browser","observe","--session","a","--limit","201"],
            vec!["texo","browser","wait","--session","a","--snapshot","s","--until","b","--timeout-ms","20001"],
        ] { assert!(crate::Cli::try_parse_from(args).is_err()); }
        let action=Action::Navigate { target:ExactTarget{target:EnvironmentTarget{session:Some("a".into()),environment:None,actor:None,lease:None},tab:"b".into()},snapshot:"s".into(),url:"https://user:secret@example.org".into(),json:true };
        assert!(request(action).is_err());
    }
    #[test]
    fn identity_commands_and_open_selection() {
        for args in [
            vec!["texo", "browser", "profiles", "--limit", "200"],
            vec!["texo", "browser", "tabs", "--session", "exact", "--offset", "40"],
            vec!["texo", "open", "https://example.invalid", "--profile", "default"],
            vec!["texo", "open", "https://example.invalid", "--profile-name", "demo"],
            vec!["texo", "browser", "set-profile", "--session", "exact", "--tab", "old", "--profile-name", "demo"],
        ] { assert!(crate::Cli::try_parse_from(args).is_ok()); }
        for args in [
            vec!["texo", "open", "https://example.invalid", "--profile", "default", "--profile-name", "demo"],
            vec!["texo", "browser", "set-profile", "--session", "exact", "--profile", "default"],
            vec!["texo", "browser", "profiles", "--limit", "201"],
            vec!["texo", "browser", "set-profile", "--session", "exact", "--tab", "current"],
        ] { assert!(crate::Cli::try_parse_from(args).is_err()); }
        assert!(ProfileOptions::default().resolve(Some("remote")).unwrap().is_none());
        assert!(ProfileOptions {profile:Some("default".into()),profile_name:None}.resolve(Some("remote")).is_err());
        let selected = request(Action::SetProfile {target: ExactTarget {target:EnvironmentTarget {session:Some("s".into()),environment:None,actor:None,lease:None},tab:"t".into()},
            profile:ProfileOptions {profile:None,profile_name:Some("demo".into())},json:true}).unwrap();
        assert_eq!(selected["profile"], json!({"name":"demo"}));
        assert_eq!(selected["target"], json!({"session":"s","tab":"t"}));
        assert!(request(Action::SetProfile {target:ExactTarget {target:EnvironmentTarget {session:Some("s".into()),environment:None,actor:None,lease:None},tab:"t".into()},profile:ProfileOptions::default(),json:true}).is_err());
    }
    #[test]
    fn environment_cli_preserves_exact_actor_and_lease() {
        use crate::{Cli, Command};
        let parsed = Cli::try_parse_from(["texo", "browser", "observe", "--environment", "env-a",
            "--actor", "task-a", "--lease", "token-a"]).unwrap();
        let Command::Browser { action, .. } = parsed.command else { panic!("browser command") };
        let value = request(action).unwrap();
        assert_eq!(value["target"]["environment"], "env-a");
        assert_eq!(value["target"]["actor"], "task-a");
        assert_eq!(value["target"]["lease"], "token-a");
        assert!(value["target"]["session"].is_null());
        for args in [
            vec!["texo", "browser", "observe", "--environment", "env-a"],
            vec!["texo", "browser", "observe", "--environment", "env-a", "--actor", "task-a"],
            vec!["texo", "browser", "observe", "--session", "web-a", "--environment", "env-a", "--actor", "task-a", "--lease", "token-a"],
            vec!["texo", "browser", "environment", "acquire", "--environment", "env-a", "--actor", "task-a", "--seconds", "121"],
            vec!["texo", "browser", "environment", "resume", "--environment", "env-a"],
        ] { assert!(Cli::try_parse_from(args).is_err()); }
    }
    #[test]
    fn environment_control_requests_do_not_navigate() {
        let value = request(Action::Environment { action: EnvironmentAction::Bind {
            environment: "env-a".into(), actor: "task-a".into(), json: true,
        }}).unwrap();
        assert_eq!(value["action"], "environment_bind");
        assert_eq!(value["environment"], "env-a");
        assert_eq!(value["actor"], "task-a");
        assert!(value.get("url").is_none());
    }

    #[test]
    fn remote_browser_only_accepts_environment_scoped_actions() {
        for value in [
            json!({"op":"query", "action":"environment_list"}),
            json!({"op":"browser", "action":"tabs"}),
            json!({"op":"browser", "action":"act", "target":{"session":"private-tab"}}),
            json!({"op":"browser", "action":"unknown"}),
        ] { assert!(validate_remote(&value).is_err()); }
        for value in [
            json!({"op":"browser", "action":"environment_list"}),
            json!({"op":"browser", "action":"observe", "target":{"environment":"env-a","actor":"worker/task","lease":"l"}}),
        ] { assert!(validate_remote(&value).is_ok()); }
    }
    #[tokio::test]
    async fn remote_browser_rejects_oversized_and_non_browser_requests_without_host_access() {
        for body in [vec![b'x'; 65537], br#"{"op":"query","action":"environment_list"}"#.to_vec()] {
            let (status, body) = remote_body(&body).await;
            assert_eq!(status, 200);
            let value: Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(value["ok"], false);
            assert_eq!(value["error"]["code"], "remote_browser_unavailable");
        }
    }

    #[test]
    fn query_and_fixed_ids_preserve_the_original_request_without_page_authority() {
        use crate::{Cli, Command};
        use clap::Parser;
        let original="00112233445566778899aabbccddeeff";
        let fixed="12345678-1234-4234-8234-123456789abc";
        for args in [
            vec!["texo","browser","--request-id",fixed,"environment","query","--request",original,"--environment","env-a","--actor","task-a"],
            vec!["texo","browser","environment","query","--request",original,"--environment","env-a","--actor","task-a","--request-id",fixed],
        ] {
            let cli=Cli::try_parse_from(args).unwrap();
            let Command::Browser{action,request_id}=cli.command else{panic!("browser command")};
            assert_eq!(request_id.as_deref(),Some(fixed));
            let value=request(action).unwrap();
            assert_eq!(value["action"],"environment_query");assert_eq!(value["original_request"],original);
            assert_eq!(value["authority"],json!({"environment":"env-a","actor":"task-a"}));
            for field in ["lease","tab","snapshot","url","kind","text"] {assert!(value.get(field).is_none());}
            assert!(validate_remote(&value).is_ok());
        }
        assert!(Cli::try_parse_from(["texo","browser","--request-id","invalid","environment","list"]).is_err());
        assert!(Cli::try_parse_from(["texo","browser","environment","query","--request",original,"--session","web","--actor","task"]).is_err());
        let old_result=json!({"ok":true,"lease":{"token":"original"}});
        let printed=output(&old_result,Some(fixed));
        assert_eq!(printed["version"],1);assert_eq!(printed["result"],old_result);assert_eq!(printed["request_id"],fixed);
        assert_eq!(output(&json!({"error":{"code":"transport_or_request_error"}}),Some(fixed))["request_id"],fixed);
    }

    #[tokio::test]
    async fn remote_query_is_read_only_and_errors_retain_the_original_id() {
        let original="00112233445566778899aabbccddeeff";
        for authority in [json!({"environment":"e","actor":"a"}),json!({"session":"web"}),json!({"actor":"a"}),json!({})] {
            assert!(validate_remote(&json!({"op":"browser","action":"environment_query","original_request":original,"authority":authority})).is_ok());
        }
        for authority in [json!({"environment":"e","lease":"secret"}),json!({"session":"s","actor":"a"}),json!({"actor":null})] {
            assert!(validate_remote(&json!({"op":"browser","action":"environment_query","original_request":original,"authority":authority})).is_err());
        }
        assert!(validate_remote(&json!({"op":"browser","action":"environment_query","original_request":original,"authority":{"actor":"a","environment":"e"},"url":"https://invalid.example"})).is_err());
        let body=serde_json::to_vec(&json!({"op":"query","action":"environment_list","request_id":original})).unwrap();
        let(status,bytes)=remote_body(&body).await;assert_eq!(status,200);
        let reply:Value=serde_json::from_slice(&bytes).unwrap();assert_eq!(reply["ok"],false);assert_eq!(reply["request_id"],original);
    }

}
