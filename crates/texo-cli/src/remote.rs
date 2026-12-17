//!
//!

use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use texo_proto::broker::{Request, Response};
use texo_proto::remote::{RemoteInfo, RemoteLabels, RemoteSpec, RemoteState, RemoteStatus, machine_caption};

use crate::client::Client;

///
pub async fn info(start: bool) -> Result<()> {
    println!("{}", serde_json::to_string(&snapshot(start).await?)?);
    Ok(())
}

pub(crate) async fn snapshot(start: bool) -> Result<RemoteInfo> {
    let root = texo_proto::paths::root();
    let broker_build = if start {
        match Client::connect().await {
            Ok(mut client) => client.hello().await.map(|id| id.build),
            Err(e) => {
                eprintln!("[texo] Cannot start remote broker: {e:#}");
                None
            }
        }
    } else {
        match Client::connect_existing().await {
            Some(mut client) => client.hello().await.map(|id| id.build),
            None => None,
        }
    };

    let app = crate::mac_update::bundle_version();
    let (build, broker_build) = crate::mac_update::product_versions(
        app.as_ref().map(|(build, _)| build.as_str()),
        texo_proto::BUILD_SHA,
        broker_build,
    );
    let info = RemoteInfo {
        texo_bin: std::env::current_exe()
            .ok()
            .map(|path| path.display().to_string()),
        home: std::env::var("HOME").unwrap_or_default(),
        texo_home: root.display().to_string(),
        broker_socket: texo_proto::paths::broker_socket().display().to_string(),
        build,
        broker_build,
        broker_stdio: true,
        machine: texo_proto::paths::machine_id(),
    };
    Ok(info)
}

///
pub async fn stop_broker() -> Result<()> {
    match Client::connect_existing().await {
        Some(mut client) => {
            let _ = client.request(Request::Shutdown).await;
            println!("broker stopped");
        }
        None => println!("broker is not running"),
    }
    Ok(())
}

pub async fn add(spec: RemoteSpec) -> Result<()> {
    texo_proto::validate_remote_name(&spec.name).map_err(anyhow::Error::msg)?;
    if !spec.host.starts_with("relay:") {
        bail!("Manual SSH remotes were removed; sign in to the same sync account on the target machine, or use `texo remote add <name> <device> --relay`");
    }
    let mut client = Client::connect().await?;
    let res = client.request(Request::AddRemote { spec }).await?;
    let Response::Remote { remote } = res else {
        bail!("broker returned an unexpected response");
    };
    print_one(&remote);
    if !remote.state.is_up() {
        println!();
        println!("Not connected yet. Make sure the target machine is signed in to the same sync account and stays online.");
    }
    Ok(())
}

pub async fn list(json: bool) -> Result<()> {
    let mut client = Client::connect().await?;
    let Response::Remotes { mut remotes } = client.request(Request::ListRemotes).await? else {
        bail!("broker returned an unexpected response");
    };
    // An older broker omits the label. Look up the same vault projection once per listing.
    if remotes.iter().any(|remote| remote.display_name.is_none()) {
        let labels = RemoteLabels::load_in(&texo_proto::paths::root());
        for remote in &mut remotes {
            remote.display_name.get_or_insert_with(|| {
                labels.for_spec(&remote.spec).unwrap_or(&remote.spec.name).to_owned()
            });
        }
    }
    if json {
        println!("{}", serde_json::to_string_pretty(&remotes)?);
        return Ok(());
    }
    if remotes.is_empty() {
        println!("No remotes configured. Machines signed in to the same sync account are discovered automatically.");
        return Ok(());
    }
    for remote in &remotes {
        print_one(remote);
    }
    Ok(())
}

pub async fn agent_tools(name: &str, args: &[String]) -> Result<()> {
    let mut client = Client::connect().await?;
    let Response::Remotes { remotes } = client.request(Request::ListRemotes).await? else {
        bail!("broker returned an unexpected response");
    };
    let remote = remotes
        .into_iter()
        .find(|r| r.spec.name == name)
        .with_context(|| format!("No remote named {name}; no Agent command was executed"))?;
    let Some(host) = remote.spec.host.strip_prefix("relay:") else {
        bail!("Manual SSH connection for remote {name} was removed; use an account connection");
    };
    if crate::relay_client::agent_tools_via_tunnel(name, args).await? {
        return Ok(());
    }
    crate::relay_client::agent_tools(host, args).await
}

pub async fn remove(name: &str) -> Result<()> {
    let mut client = Client::connect().await?;
    client
        .request(Request::RemoveRemote {
            name: name.to_string(),
        })
        .await?;
    println!("{name} removed from the list. The remote machine is unchanged and its sessions are still running.");
    Ok(())
}

pub async fn set_connected(name: &str, connected: bool) -> Result<()> {
    let mut client = Client::connect().await?;
    let req = if connected {
        Request::ConnectRemote {
            name: name.to_string(),
        }
    } else {
        Request::DisconnectRemote {
            name: name.to_string(),
        }
    };
    let Response::Remote { remote } = client.request(req).await? else {
        bail!("broker returned an unexpected response");
    };
    print_one(&remote);
    Ok(())
}

fn print_one(remote: &RemoteStatus) {
    let state = match &remote.state {
        _ if remote.is_self => "Local machine (phones connect here through relay; no connection needed here)".into(),
        RemoteState::Up { build, .. } => format!(
            "Connected{}",
            match build {
                Some(build) => format!("  core {build}"),
                None => "  Core version unavailable (remote is too old)".into(),
            }
        ),
        RemoteState::Connecting => "Connecting".into(),
        RemoteState::Down => "Disconnected".into(),
        RemoteState::Failed { message } => format!("Cannot connect: {message}"),
    };
    println!(
        "{:<12} {:<28} {}",
        machine_caption(
            &remote.spec.name,
            remote.display_name.as_deref().unwrap_or(&remote.spec.name),
        ),
        remote.spec.host, state
    );
    if remote.state.is_up() {
        println!("{:<12} {}", "", remote.socket.display());
    }
}


pub struct InstallOptions {
    pub name: String,
    pub no_proxy: bool,
    pub source: Option<PathBuf>,
    pub build_sha: Option<String>,
}

pub async fn install(opts: InstallOptions) -> Result<()> {
    let _ = opts.no_proxy;
    let mut client = Client::connect().await?;
    let Response::Remotes { remotes } = client.request(Request::ListRemotes).await? else {
        bail!("broker returned an unexpected response");
    };
    let Some(remote) = remotes.into_iter().find(|r| r.spec.name == opts.name) else {
        bail!("No remote named {}", opts.name);
    };
    if !remote.spec.host.starts_with("relay:") {
        bail!(
            "Manual SSH installation was removed; use an account connection and run texo remote update {}",
            opts.name
        );
    }
    if opts.source.is_some() || opts.build_sha.is_some() {
        bail!("Account remote updates only install officially published packages");
    }
    update(&opts.name, None).await
}

/// Account peers use their own published product, never the caller's OS binary.
pub async fn update(name: &str, parent: Option<String>) -> Result<()> {
    let mut client = Client::connect().await?;
    let parent = match parent.or_else(|| std::env::var("TEXO_SESSION").ok().filter(|s| !s.is_empty())) {
        Some(parent) => {
            let id = parent.strip_prefix("local/").unwrap_or(&parent);
            anyhow::ensure!(!id.contains('/'), "Update parent session must belong to the initiating machine; use ID or local/ID");
            let id = crate::resolve(&mut client, id).await.context("Update parent session not verified; nothing created")?;
            Some(texo_proto::SessionId::from_raw(format!("local/{id}")))
        }
        None => None,
    };
    let Response::Remotes { remotes } = client.request(Request::ListRemotes).await? else {
        bail!("Invalid remote list");
    };
    let remote = remotes
        .into_iter()
        .find(|r| r.spec.name == name)
        .context("Remote machine not found")?;
    if !remote.spec.host.starts_with("relay:") {
        bail!("Manual SSH remotes were removed; only machines on the same account can be updated");
    }
    if remote.spec.host.starts_with("relay:mac-") {
        crate::mac_update::remote_update(name, parent).await
    } else {
        crate::core_update::remote_update(name, parent).await
    }
}
