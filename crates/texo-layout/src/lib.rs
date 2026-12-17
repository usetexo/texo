//! Platform-independent workspace commands and operation reduction.
//! Native hosts provide account isolation, encrypted storage and transport.
pub mod commands;
pub mod context;
pub mod control_plane;
pub mod file_store;
pub mod host;
pub mod intents;
pub mod journal;
pub mod layout;
pub mod operations;
pub mod replica;
pub mod session_directory;
pub mod session_rows;
pub mod snapshot;
pub mod sync_codec;
pub mod sync_scheduler;
pub mod vault_state;
#[cfg(feature = "client-tools")]
pub use texo_client_tools::{domain, markdown};
pub use texo_crypto as sync_crypto;
#[cfg(feature = "transport")]
pub use texo_transport;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::ffi::{CString, c_char};

pub fn dispatch(input: Value) -> Result<Value> {
    let method = input["method"].as_str().context("missing method")?;
    if let Some(value) = sync_crypto::dispatch(method, &input)? {
        return Ok(value);
    }
    if let Some(value) = sync_scheduler::dispatch(method, &input)? {
        return Ok(value);
    }
    #[cfg(feature = "client-tools")]
    if let Some(value) = texo_client_tools::dispatch(method, &input)? {
        return Ok(value);
    }
    #[cfg(feature = "transport")]
    if let Some(value) = texo_transport::route_policy::dispatch(method, &input)? {
        return Ok(value);
    }
    match method {
        #[cfg(unix)]
        "prepare_data_root" => {
            let backup = texo_storage::root_migration::prepare_environment()?;
            Ok(json!({"backup": backup}))
        }
        "cp_mutate" | "cp_get" | "cp_list" | "cp_summary" => {
            let root = std::path::Path::new(input["root"].as_str().context("missing root")?);
            match method {
                "cp_mutate" => control_plane::mutate(root, &input),
                "cp_get" => control_plane::get(
                    root,
                    input["collection"].as_str().context("missing collection")?,
                    input["entity_id"].as_str().context("missing entity_id")?,
                ),
                "cp_list" => control_plane::list(
                    root,
                    input["collection"].as_str().context("missing collection")?,
                    input
                        .get("status")
                        .map(|v| v.as_str().context("invalid status"))
                        .transpose()?,
                    input
                        .get("workspace")
                        .map(|v| v.as_str().context("invalid workspace"))
                        .transpose()?,
                ),
                _ => control_plane::summary(root),
            }
        }
        "cp_derive_lease_key" => {
            use base64::Engine as _;
            let master = zeroize::Zeroizing::new(
                base64::engine::general_purpose::STANDARD
                    .decode(input["masterKey"].as_str().context("missing masterKey")?)?,
            );
            anyhow::ensure!(master.len() == 32, "invalid vault key length");
            let index = sync_crypto::index_key(&master)?;
            Ok(json!({"leaseKey": control_plane::derive_lease_key(&*index,
                input["namespace"].as_str().context("missing namespace")?,
                input["id"].as_str().context("missing id")?)}))
        }
        "intents" => intents::apply(
            std::path::Path::new(input["root"].as_str().context("missing intent root")?),
            input["action"].clone(),
        ),
        "resolve_context" => Ok(context::resolve(
            &input["layout"],
            &input["workspace"],
            input["folder"].as_str(),
            input["machine"].as_str().unwrap_or("local"),
        )),
        "store_page" => file_store::page(
            std::path::Path::new(input["root"].as_str().context("missing store root")?),
            input["account"]
                .as_str()
                .context("missing account fingerprint")?,
            input["request"].clone(),
        ),
        "store_apply" => file_store::apply(
            std::path::Path::new(input["root"].as_str().context("missing store root")?),
            input["account"]
                .as_str()
                .context("missing account fingerprint")?,
            input["request"].clone(),
        ),
        "host_operation_context" => Ok(serde_json::to_value(file_store::operation_context(
            &host::host_dir(std::path::Path::new(
                input["root"].as_str().context("missing host root")?,
            )),
            &host::account_fingerprint(std::path::Path::new(
                input["root"].as_str().context("missing host root")?,
            )),
        )?)?),
        "host_merge_operations" => {
            host::merge_operations(
                std::path::Path::new(input["root"].as_str().context("missing host root")?),
                input["operations"]
                    .as_array()
                    .context("missing native operations")?,
            )?;
            Ok(json!({"merged": true}))
        }
        "host_handle" => host::handle(
            std::path::Path::new(input["root"].as_str().context("missing host root")?),
            input["machine"].as_str().unwrap_or("local"),
            input.get("seed").filter(|v| !v.is_null()),
            &input["request"],
        ),
        "host_sync_cursor" => {
            let (cursor, epoch) = host::sync_cursor(std::path::Path::new(
                input["root"].as_str().context("missing host root")?,
            ))?;
            Ok(json!({ "cursor": cursor, "epoch": epoch }))
        }
        "host_set_sync_cursor" => {
            host::set_sync_cursor(
                std::path::Path::new(input["root"].as_str().context("missing host root")?),
                input["cursor"].as_u64().unwrap_or(0),
                input["epoch"].as_i64().unwrap_or(0),
            )?;
            Ok(json!({ "ok": true }))
        }
        "sync_prepare_push" => {
            use base64::Engine as _;
            let key = base64::engine::general_purpose::STANDARD
                .decode(input["masterKey"].as_str().context("missing masterKey")?)?;
            sync_codec::prepare_push(
                std::path::Path::new(input["root"].as_str().context("missing root")?),
                &key,
                input["limit"].as_u64().unwrap_or(64) as usize,
            )
        }
        "sync_apply_pull" => {
            use base64::Engine as _;
            let key = base64::engine::general_purpose::STANDARD
                .decode(input["masterKey"].as_str().context("missing masterKey")?)?;
            let changes = input["changes"].as_array().cloned().unwrap_or_default();
            sync_codec::apply_pull(
                std::path::Path::new(input["root"].as_str().context("missing root")?),
                &key,
                &changes,
                input["nextCursor"].as_u64().unwrap_or(0),
                input["epoch"].as_i64().unwrap_or(1),
            )
        }
        "sync_ack_push" => {
            let ids: Vec<String> = input["acked"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect();
            sync_codec::ack_push(
                std::path::Path::new(input["root"].as_str().context("missing root")?),
                &ids,
            )
        }
        "prepare_archive" => Ok(serde_json::to_value(replica::archive(
            &serde_json::from_value::<Vec<operations::Operation>>(input["operations"].clone())?,
            input["session"].as_str().context("missing session")?,
            input["archived"]
                .as_bool()
                .context("missing archive value")?,
            input["writer"].as_str().context("missing writer")?,
        )?)?),
        "index" => Ok(serde_json::to_value(replica::index(
            &serde_json::from_value::<Vec<operations::Operation>>(input["operations"].clone())?,
        ))?),
        "prepare_edit" => Ok(serde_json::to_value(replica::prepare_edit(
            serde_json::from_value(input["edit"].clone())?,
        )?)?),
        "prepare_edit_with_basis" => {
            let edit: replica::Edit = serde_json::from_value(input["edit"].clone())?;
            let mut context = edit.operations.clone();
            let added = replica::prepare_edit(edit)?;
            context.extend(added.iter().cloned());
            Ok(json!({"added": added, "basis": operations::checkpoint_basis(&context)}))
        }
        "collect" => Ok(serde_json::to_value(replica::collect(
            serde_json::from_value(input["collection"].clone())?,
        )?)?),
        "inactive" => Ok(serde_json::to_value(operations::inactive(
            &serde_json::from_value::<Vec<operations::Operation>>(input["operations"].clone())?,
            &serde_json::from_value(input["aliases"].clone())?,
        ))?),
        "projection" => {
            let ops: Vec<operations::Operation> =
                serde_json::from_value(input["operations"].clone())?;
            let aliases = input.get("aliases").cloned().unwrap_or_else(|| json!({}));
            Ok(serde_json::to_value(operations::project(
                &ops,
                &serde_json::from_value(aliases)?,
            ))?)
        }
        "checkpoint_basis" => {
            let ops: Vec<operations::Operation> =
                serde_json::from_value(input["operations"].clone())?;
            Ok(serde_json::to_value(operations::checkpoint_basis(&ops))?)
        }
        "redundant_observations" => {
            let ops =
                serde_json::from_value::<Vec<operations::Operation>>(input["operations"].clone())?;
            Ok(serde_json::to_value(operations::redundant_observations(
                &ops,
            ))?)
        }
        "seed" => {
            let op = operations::seed(
                serde_json::from_value(input["legacy"].clone())?,
                serde_json::from_value(input["local"].clone())?,
                serde_json::from_value(input["domains"].clone())?,
            )?;
            Ok(json!({"operation":op}))
        }
        "command" => Ok(serde_json::to_value(commands::build(
            input["command"].clone(),
            serde_json::from_value(input["fields"].clone())?,
            input["actor"].as_str().context("missing actor")?,
            input["counter"].as_i64().context("missing counter")?,
            input["owner"].as_str().context("missing owner")?,
            &serde_json::from_value(input["aliases"].clone())?,
        )?)?),
        "snapshot" => snapshot::materialize(
            &serde_json::from_value(input["fields"].clone())?,
            input["current"].clone(),
            &serde_json::from_value(input["identity"].clone())?,
            serde_json::from_value(
                input
                    .get("preserving")
                    .cloned()
                    .unwrap_or_else(|| json!([])),
            )?,
        ),
        "catalog" => snapshot::catalog(&serde_json::from_value(input["fields"].clone())?),
        "capture" => Ok(serde_json::to_value(snapshot::capture(
            input["state"].clone(),
            &serde_json::from_value(input["identity"].clone())?,
            serde_json::from_value(input.get("excluding").cloned().unwrap_or_else(|| json!([])))?,
        ))?),
        "between" => Ok(json!(operations::between(
            input["lower"].as_str(),
            input["upper"].as_str()
        )?)),
        "edit" => Ok(
            json!({"operation": operations::edit(serde_json::from_value(input["edit"].clone())?)?}),
        ),
        "stationary" => {
            let before = serde_json::from_value::<Vec<Vec<String>>>(input["before"].clone())?;
            let after = serde_json::from_value::<Vec<Vec<String>>>(input["after"].clone())?;
            Ok(serde_json::to_value(operations::stationary(
                &before, &after,
            ))?)
        }
        "mutate" => {
            let mut state = input["state"].clone();
            let command = serde_json::from_value(input["command"].clone())?;
            layout::mutate(&mut state, command)?;
            for workspace in state["list"].as_array_mut().into_iter().flatten() {
                if workspace
                    .get("remoteCwds")
                    .and_then(Value::as_object)
                    .is_some_and(serde_json::Map::is_empty)
                {
                    workspace.as_object_mut().unwrap().remove("remoteCwds");
                }
                let layout = workspace
                    .as_object_mut()
                    .context("invalid workspace")?
                    .entry("layout")
                    .or_insert_with(|| json!({}));
                let layout = layout.as_object_mut().context("invalid layout")?;
                for (key, value) in [
                    ("folders", json!([])),
                    ("priority", json!({})),
                    ("placement", json!({})),
                    ("order", json!({})),
                ] {
                    layout.entry(key).or_insert(value);
                }
                for key in [
                    "tags",
                    "tagColors",
                    "status",
                    "notes",
                    "suspended",
                    "temporary",
                    "mergedContainers",
                    "rootExternals",
                ] {
                    if layout.get(key).is_some_and(|v| {
                        v.as_array().is_some_and(Vec::is_empty)
                            || v.as_object().is_some_and(serde_json::Map::is_empty)
                    }) {
                        layout.remove(key);
                    }
                }
                for folder in layout
                    .get_mut("folders")
                    .and_then(Value::as_array_mut)
                    .into_iter()
                    .flatten()
                {
                    if folder
                        .get("remoteCwds")
                        .and_then(Value::as_object)
                        .is_some_and(serde_json::Map::is_empty)
                    {
                        folder.as_object_mut().unwrap().remove("remoteCwds");
                    }
                }
            }
            Ok(state)
        }
        other => bail!("unknown domain method: {other}"),
    }
}

/// Versioned JSON boundary. Returned UTF-8 belongs to the kernel until `texo_layout_free`.
/// No panic or Rust object crosses the native ABI. Errors never publish a partial value.
///
/// # Safety
/// `input` must reference `length` readable bytes for this call's duration.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_layout_call(input: *const u8, length: usize) -> *mut c_char {
    let result = std::panic::catch_unwind(|| -> Result<Value> {
        anyhow::ensure!(
            !input.is_null() && length <= 64 * 1024 * 1024,
            "invalid domain request"
        );
        let bytes = unsafe { std::slice::from_raw_parts(input, length) };
        let input: Value = serde_json::from_slice(bytes)?;
        anyhow::ensure!(input["version"] == 1, "unsupported domain ABI version");
        dispatch(input)
    });
    let output = match result {
        Ok(Ok(value)) => json!({"version":1,"value":value}),
        Ok(Err(error)) => json!({"version":1,"error":error.to_string()}),
        Err(_) => json!({"version":1,"error":"domain rejected malformed input"}),
    };
    CString::new(output.to_string())
        .expect("JSON escapes NUL")
        .into_raw()
}

/// # Safety
/// The pointer must be a non-freed result of `texo_layout_call`, `texo_layout_vault_call`
/// or `texo_layout_directory_call`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_layout_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

/// Opaque resident vault state handle owned by the native host.
pub struct TexoLayoutVault(std::sync::Mutex<vault_state::VaultState>);

#[unsafe(no_mangle)]
pub extern "C" fn texo_layout_vault_new() -> *mut TexoLayoutVault {
    Box::into_raw(Box::new(TexoLayoutVault(std::sync::Mutex::new(
        vault_state::VaultState::new(),
    ))))
}

/// # Safety
/// The pointer must be a non-freed handle from `texo_layout_vault_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_layout_vault_free(vault: *mut TexoLayoutVault) {
    if !vault.is_null() {
        drop(unsafe { Box::from_raw(vault) });
    }
}

/// Versioned JSON boundary for resident vault operations. Returned UTF-8 belongs
/// to the kernel until `texo_layout_free`.
///
/// # Safety
/// `vault` must be a valid handle from `texo_layout_vault_new` and `input` must
/// reference `length` readable bytes for this call's duration.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_layout_vault_call(
    vault: *mut TexoLayoutVault,
    input: *const u8,
    length: usize,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<Value> {
        anyhow::ensure!(
            !vault.is_null() && !input.is_null() && length <= 64 * 1024 * 1024,
            "invalid vault domain request"
        );
        let bytes = unsafe { std::slice::from_raw_parts(input, length) };
        let handle = unsafe { &*vault };
        let mut guard = handle
            .0
            .lock()
            .map_err(|_| anyhow::anyhow!("vault handle lock poisoned"))?;
        vault_state::dispatch_bytes(&mut guard, bytes)
    }));
    let output = match result {
        Ok(Ok(value)) => json!({"version":1,"value":value}),
        Ok(Err(error)) => json!({"version":1,"error":error.to_string()}),
        Err(_) => json!({"version":1,"error":"domain rejected malformed input"}),
    };
    CString::new(output.to_string())
        .expect("JSON escapes NUL")
        .into_raw()
}

/// Opaque resident session directory handle owned by the native host
/// (see `session_directory`: per-machine active sessions, archived ids, offline state).
pub struct TexoLayoutDirectory(std::sync::Mutex<session_directory::SessionDirectory>);

#[unsafe(no_mangle)]
pub extern "C" fn texo_layout_directory_new() -> *mut TexoLayoutDirectory {
    Box::into_raw(Box::new(TexoLayoutDirectory(std::sync::Mutex::new(
        session_directory::SessionDirectory::new(),
    ))))
}

/// # Safety
/// The pointer must be a non-freed handle from `texo_layout_directory_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_layout_directory_free(directory: *mut TexoLayoutDirectory) {
    if !directory.is_null() {
        drop(unsafe { Box::from_raw(directory) });
    }
}

/// Versioned JSON boundary for resident session directory operations. Returned
/// UTF-8 belongs to the kernel until `texo_layout_free`.
///
/// # Safety
/// `directory` must be a valid handle from `texo_layout_directory_new` and `input`
/// must reference `length` readable bytes for this call's duration.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_layout_directory_call(
    directory: *mut TexoLayoutDirectory,
    input: *const u8,
    length: usize,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<Value> {
        anyhow::ensure!(
            !directory.is_null() && !input.is_null() && length <= 64 * 1024 * 1024,
            "invalid directory domain request"
        );
        let bytes = unsafe { std::slice::from_raw_parts(input, length) };
        let handle = unsafe { &*directory };
        let mut guard = handle
            .0
            .lock()
            .map_err(|_| anyhow::anyhow!("directory handle lock poisoned"))?;
        guard.try_call(serde_json::from_slice(bytes)?)
    }));
    let output = match result {
        Ok(Ok(value)) => json!({"version":1,"value":value}),
        Ok(Err(error)) => json!({"version":1,"error":error.to_string()}),
        Err(_) => json!({"version":1,"error":"domain rejected malformed input"}),
    };
    CString::new(output.to_string())
        .expect("JSON escapes NUL")
        .into_raw()
}

#[cfg(test)]
mod directory_abi_tests {
    use super::*;

    fn call(directory: *mut TexoLayoutDirectory, request: &str) -> Value {
        let out = unsafe { texo_layout_directory_call(directory, request.as_ptr(), request.len()) };
        let text = unsafe { std::ffi::CStr::from_ptr(out) }.to_str().unwrap().to_string();
        unsafe { texo_layout_free(out) };
        serde_json::from_str(&text).unwrap()
    }

    #[test]
    fn the_directory_handle_keeps_state_across_calls() {
        let directory = texo_layout_directory_new();
        let reset = call(directory, r#"{"version":1,"method":"reset","machine":"local","sessions":[{"id":"a","title":"a","created_at":1,"kind":"page","page":"settings","state":"idle","liveness":"restorable"}]}"#);
        assert_eq!(reset["value"]["active"], 1, "{reset}");
        let view = call(directory, r#"{"version":1,"method":"rows"}"#);
        assert_eq!(view["value"]["rows"][0]["key"], "local/a");
        assert!(call(directory, "not json")["error"].is_string());
        assert!(call(directory, r#"{"version":2,"method":"rows"}"#)["error"].is_string());
        let null = unsafe { texo_layout_directory_call(std::ptr::null_mut(), b"{}".as_ptr(), 2) };
        let text = unsafe { std::ffi::CStr::from_ptr(null) }.to_str().unwrap().to_string();
        unsafe { texo_layout_free(null) };
        assert!(text.contains("error"));
        unsafe { texo_layout_directory_free(directory) };
    }
}
