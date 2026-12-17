//! Auto-dispatch control and diagnostics CLI (`texo dispatch ...`).
use super::*;

#[derive(Subcommand)]
pub enum Dispatch {
    /// Show auto-dispatch configuration, HA role, active tasks, and daily count
    Status {
        #[arg(long)]
        json: bool,
    },
    /// Enable control-plane auto-dispatch on the target machine
    Enable,
    /// Disable control-plane auto-dispatch on the target machine
    Disable,
    /// Trigger one synchronous auto-dispatch pass on the target machine
    Tick {
        #[arg(long)]
        json: bool,
    },
}

pub async fn dispatch(at: Option<&str>, action: Dispatch, options: Options) -> Result<()> {
    match action {
        Dispatch::Status { json } => execute(at, ("dispatch.status", json!({}), json), options).await,
        Dispatch::Tick { json } => execute(at, ("dispatch.tick", json!({}), json), options).await,
        Dispatch::Enable => set_enabled(at, true).await,
        Dispatch::Disable => set_enabled(at, false).await,
    }
}

async fn set_enabled(at: Option<&str>, enabled: bool) -> Result<()> {
    let mut client = crate::broker(at).await?;
    let Response::EngineSettings { value, .. } = client.request(Request::EngineSettingsGet).await?
    else {
        bail!("Target Core does not support engine settings");
    };
    let mut auto_dispatch = value
        .get("auto_dispatch")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    auto_dispatch.insert("enabled".into(), json!(enabled));
    let Response::EngineSettings { value, revision } = client
        .request(Request::EngineSettingsPatch {
            patch: json!({ "auto_dispatch": Value::Object(auto_dispatch) }),
        })
        .await?
    else {
        bail!("Failed to update auto_dispatch settings");
    };
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "revision": revision,
            "auto_dispatch": value.get("auto_dispatch").cloned().unwrap_or_else(|| json!({"enabled": enabled})),
        }))?
    );
    Ok(())
}
