//! Headless enrollment uses the same account/vault format as Swift and Android.
//! Only the relay credential and this host's derived key survive login.
use std::fs::{File, OpenOptions};
use std::io::{BufRead, IsTerminal, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[cfg(test)]
use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use anyhow::{Context, Result, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::Sha256;
use zeroize::Zeroizing;

use crate::client::Client;
use texo_proto::{
    broker::{Request, Response},
    paths,
};

#[derive(Serialize, Deserialize)]
struct Account {
    email: String,
    server: String,
    name: String,
    instance: String,
    registered: bool,
}

pub(super) fn secure_write(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("Configuration path has no parent directory")?;
    std::fs::create_dir_all(parent)?;
    let temporary = parent.join(format!(".core-{:032x}", rand::random::<u128>()));
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&temporary, path)?;
        Ok(())
    })();
    let _ = std::fs::remove_file(temporary);
    result
}

// flock is released even after a crash. Never remove this inode while it is locked.
fn lock(root: &Path) -> Result<File> {
    std::fs::create_dir_all(root)?;
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(root.join("core-account.lock"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        .context("Another Core login or logout command is running")?;
    Ok(file)
}

fn read_account(root: &Path) -> Result<Option<Account>> {
    match std::fs::read(root.join("core-account.json")) {
        Ok(bytes) => Ok(Some(
            serde_json::from_slice(&bytes).context("Core account configuration is corrupt")?,
        )),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn check_owner(root: &Path, previous: Option<&Account>) -> Result<()> {
    // Desktop owns its credentials and vault. Do not silently replace them.
    ensure!(
        !root.join("web-credentials.json").exists() && !root.join("web-credentials.sqlite3").exists()
            && !root.join("web-credentials.sqlite3.migrated").exists() && !root.join("web-vault.key").exists(),
        "This directory is used by the desktop App; use a standalone Core installation or set TEXO_HOME=$HOME/.texo-core"
    );
    ensure!(
        previous.is_some() || !root.join("relay.json").exists(),
        "This directory already has relay configuration from another entry point; use a different TEXO_HOME for standalone Core"
    );
    Ok(())
}

fn normalize_server(raw: &str) -> Result<String> {
    ensure!(!raw.trim().is_empty(), "Specify the self-hosted sync server URL with --server");
    let url = reqwest::Url::parse(raw).context("Invalid sync server URL")?;
    let local = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    ensure!(
        url.scheme() == "https" || (local && url.scheme() == "http"),
        "Sync server must use HTTPS"
    );
    ensure!(
        url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none(),
        "Sync URL must not contain credentials, query parameters or a fragment"
    );
    Ok(url.as_str().trim_end_matches('/').to_string())
}

fn derive(password: &[u8], email: &str) -> Result<(Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>)> {
    texo_crypto::derive_account(password, email)
}

fn hkdf(key: &[u8], salt: &[u8], info: &[u8]) -> Zeroizing<[u8; 32]> {
    texo_crypto::hkdf_sha256_32(key, salt, info)
}

fn open(key: &[u8], encoded: &str, aad: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let bytes = B64.decode(encoded).context("Ciphertext is not base64")?;
    texo_crypto::aes_gcm_open(key, &bytes, aad)
        .map_err(|_| anyhow::anyhow!("Cannot decrypt account data; server list was not modified"))
}

fn entry_id(key: &[u8], name: &str) -> String {
    let index = texo_crypto::index_key(key).expect("vault key");
    texo_crypto::entry_id(&*index, &format!("remote-record\n{name}")).expect("HMAC key")
}

fn seal_record(key: &[u8], id: &str, record: &Value) -> Result<String> {
    let entry = texo_crypto::entry_key(key)?;
    let bytes = texo_crypto::aes_gcm_seal(&*entry, &serde_json::to_vec(record)?, id.as_bytes())
        .map_err(|_| anyhow::anyhow!("Failed to encrypt server record"))?;
    Ok(B64.encode(bytes))
}

/// Preserve all unknown fields and unrelated ciphertext, including undecryptable entries.
fn update_container(
    blob: Option<&str>,
    key: &[u8],
    account: &Account,
    owned: bool,
    root: &Path,
    executable: &Path,
) -> Result<Value> {
    let mut container: Value = match blob {
        Some(blob) => serde_json::from_slice(&B64.decode(blob)?)?,
        None => json!({"version":1,"cipher":"AES-256-GCM","kdf":"HKDF-SHA256","entries":[]}),
    };
    ensure!(
        container["version"] == 1
            && container["cipher"] == "AES-256-GCM"
            && container["kdf"] == "HKDF-SHA256",
        "Vault format is not supported by this Core; no records were written"
    );
    let id = entry_id(key, &account.name);
    let entries = container["entries"]
        .as_array_mut()
        .context("Invalid vault entries format")?;
    let matches: Vec<usize> = entries
        .iter()
        .enumerate()
        .filter(|(_, e)| e["id"] == id)
        .map(|(i, _)| i)
        .collect();
    ensure!(matches.len() <= 1, "Vault contains duplicate records; registration stopped");
    let mut record = if let Some(i) = matches.first() {
        let entry = hkdf(key, b"coai-context/web-vault/v1", b"entry");
        let record: Value = serde_json::from_slice(&open(
            &*entry,
            entries[*i]["box"].as_str().context("Record has no ciphertext")?,
            id.as_bytes(),
        )?)?;
        ensure!(
            owned || record["coreInstance"] == account.instance,
            "Account already has a server with this name; choose another --name"
        );
        ensure!(
            record["kind"] == "remote"
                && record["name"] == account.name
                && (record["relayName"] == account.name || record["deleted"] == true),
            "Server record with this name changed; use a new --name"
        );
        record
    } else {
        json!({})
    };
    record["kind"] = json!("remote");
    record["name"] = json!(account.name);
    record["host"] = json!(format!("relay:{}", account.name));
    record["relayName"] = json!(account.name);
    record["texoHome"] = json!(root);
    record["texoBin"] = json!(executable);
    record["auto"] = json!(true);
    record["desktop"] = json!(false);
    record["coreInstance"] = json!(account.instance);
    record["deleted"] = json!(false);
    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs_f64();
    record["updatedAt"] = json!(now.max(record["updatedAt"].as_f64().unwrap_or(0.0) + 0.001));
    let value = json!({"id":id,"box":seal_record(key, &id, &record)?});
    if let Some(i) = matches.first() {
        entries[*i] = value;
    } else {
        entries.push(value);
    }
    Ok(container)
}

struct Api {
    base: String,
    http: reqwest::Client,
}
impl Api {
    fn new(base: String) -> Result<Self> {
        Ok(Self {
            base,
            http: reqwest::Client::builder()
                .timeout(Duration::from_secs(30))
                .redirect(reqwest::redirect::Policy::none())
                .build()?,
        })
    }
    async fn request(
        &self,
        method: reqwest::Method,
        path: &str,
        token: Option<&str>,
        body: Option<Value>,
    ) -> Result<(u16, Value)> {
        self.request_epoch(method,path,token,body,None).await
    }
    async fn request_epoch(&self,method: reqwest::Method,path: &str,token: Option<&str>,body: Option<Value>,epoch: Option<i64>) -> Result<(u16,Value)> {
        let mut request = self.http.request(method, format!("{}{path}", self.base));
        if let Some(epoch)=epoch { request=request.header("x-texo-replica-epoch",epoch); }
        if let Some(token) = token {
            request = request.bearer_auth(token);
        }
        if let Some(body) = body {
            request = request.json(&body);
        }
        let response = request.send().await.context("Failed to connect to sync server")?;
        let status = response.status().as_u16();
        // Do not echo arbitrary server response bodies, which may reflect credentials.
        let value = response
            .json::<Value>()
            .await
            .context("Invalid sync server response format")?;
        Ok((status, value))
    }
    async fn post(&self, path: &str, token: Option<&str>, body: Value) -> Result<Value> {
        let (status, value) = self
            .request(reqwest::Method::POST, path, token, Some(body))
            .await?;
        ensure!(
            status == 200,
            "Sync request failed (HTTP {status}); 401 means incorrect account credentials or expired authorization"
        );
        Ok(value)
    }
    async fn revoke(&self, token: &str) -> Result<()> {
        let (status, _) = self
            .request(
                reqwest::Method::POST,
                "/v1/logout",
                Some(token),
                Some(json!({})),
            )
            .await?;
        ensure!(
            status == 200 || status == 401,
            "Failed to revoke authorization (HTTP {status})"
        );
        Ok(())
    }
    async fn publish(
        &self,
        token: &str,
        key: &[u8],
        account: &Account,
        owned: bool,
        root: &Path,
        executable: &Path,
    ) -> Result<()> {
        use sha2::Digest as _;
        let scope = format!("{:x}", Sha256::digest(format!("{}\n{}\n{}", account.server, account.email, B64.encode(key))));
        let pending = root.join("sync-outbox").join(format!("{scope}.json"));
        async fn send(api: &Api, token: &str, mutation: &Value, epoch: i64) -> Result<bool> {
            let (status, receipt) = api.request_epoch(reqwest::Method::POST, "/v2/replica/push", Some(token),
                Some(json!({"mutations":[mutation]})),Some(epoch)).await?;
            if status==412 { return Ok(false); }
            ensure!(status == 200, "Failed to send server changes (HTTP {status}); local outbox retained; update the sync service and retry");
            ensure!(receipt["acked"].as_array().is_some_and(|ids| ids == &vec![mutation["id"].clone()]), "Invalid change receipt; pending records retained");
            Ok(true)
        }
        for _ in 0..4 {
            let (code,status)=self.request(reqwest::Method::GET,"/v2/replica/state",Some(token),None).await?;
            ensure!(code==200,"Failed to read sync checkpoint (HTTP {code}); pending changes retained");
            let epoch=status["epoch"].as_i64().unwrap_or(1);
            let saved: Option<Value>=if pending.exists() {Some(serde_json::from_slice(&std::fs::read(&pending)?)?)} else {None};
            let saved_epoch=saved.as_ref().map(|s|s["epoch"].as_i64().unwrap_or(1));
            let old_mutation=saved.as_ref().map(|s|s.get("mutation").unwrap_or(s));
            if saved_epoch==Some(epoch) {
                if !send(self,token,old_mutation.unwrap(),epoch).await? {continue;}
                std::fs::remove_file(&pending)?;
            }
        let id = entry_id(key, &account.name);
        let (status, remote) = self.request_epoch(reqwest::Method::POST, "/v2/replica/keys", Some(token), Some(json!({"keys":[id]})),Some(epoch)).await?;
        if status==412 {continue;}
        ensure!(status == 200, "Failed to read server entries (HTTP {status}); update the sync service");
        let heads = remote["records"][0]["heads"].as_array().context("Invalid server change response")?;
        let content_key = hkdf(key, b"coai-context/web-vault/v1", b"entry");
        let mut candidates: Vec<(Value, Value)> = Vec::new();
        for head in heads {
            if head["retired"] == true { continue; }
            let box_ = head["box"].as_str().context("Invalid server entry ciphertext")?;
            let record: Value = serde_json::from_slice(&open(&*content_key, box_, id.as_bytes())?)?;
            candidates.push((record, json!({"id":id,"box":box_})));
        }
        // An earlier epoch's outbox cannot retry discarded causal parents.
        // Merge its authenticated value with the current key before publishing.
        if saved_epoch.is_some_and(|old|old!=epoch) {
            let mutation=old_mutation.unwrap();
            ensure!(mutation["key"]==id,"Pending outbox entry does not belong to this machine; original file retained");
            let box_=mutation["box"].as_str().context("Invalid pending entry ciphertext")?;
            let record: Value=serde_json::from_slice(&open(&*content_key,box_,id.as_bytes())?)?;
            candidates.push((record,json!({"id":id,"box":box_})));
        }
        candidates.sort_by(|(a,_),(b,_)| a["updatedAt"].as_f64().unwrap_or(0.0).total_cmp(&b["updatedAt"].as_f64().unwrap_or(0.0)).then(a.to_string().cmp(&b.to_string())));
        let entries: Vec<Value> = candidates.pop().map(|(_,e)| vec![e]).unwrap_or_default();
        let blob = B64.encode(serde_json::to_vec(&json!({"version":1,"cipher":"AES-256-GCM","kdf":"HKDF-SHA256","entries":entries}))?);
        let updated = update_container(Some(&blob), key, account, owned, root, executable)?;
        let entry = updated["entries"].as_array().context("Invalid enrollment record")?.iter().find(|e| e["id"] == id).context("Enrollment record is missing")?;
        let box_ = entry["box"].as_str().context("Invalid enrollment record ciphertext")?;
        let hash = format!("{:x}", Sha256::digest(box_.as_bytes()));
        let mutation = json!({"id":format!("{:x}",Sha256::digest(format!("texo-replica-event/v2\n{id}\nvalue\n{hash}"))),
            "key":id,"box":box_,"retired":false,"parents":heads.iter().map(|h|h["id"].clone()).collect::<Vec<_>>()});
        secure_write(&pending, &serde_json::to_vec(&json!({"epoch":epoch,"mutation":mutation}))?)?;
        if !send(self, token, &mutation, epoch).await? {continue;}
        std::fs::remove_file(&pending)?;
        return Ok(());
        }
        anyhow::bail!("Sync checkpoint keeps changing; pending changes retained")
    }
}

fn line(prompt: &str, secret: bool) -> Result<String> {
    let mut tty = OpenOptions::new()
        .read(true)
        .write(true)
        .open("/dev/tty")
        .context("No interactive terminal; provide --email and --password-stdin")?;
    write!(tty, "{prompt}")?;
    tty.flush()?;
    struct Restore(File, rustix::termios::Termios);
    impl Drop for Restore {
        fn drop(&mut self) {
            let _ =
                rustix::termios::tcsetattr(&self.0, rustix::termios::OptionalActions::Now, &self.1);
        }
    }
    let restore = if secret {
        let original = rustix::termios::tcgetattr(&tty)?;
        let mut hidden = original.clone();
        hidden.local_modes.remove(rustix::termios::LocalModes::ECHO);
        let guard = Restore(tty.try_clone()?, original);
        rustix::termios::tcsetattr(&tty, rustix::termios::OptionalActions::Now, &hidden)?;
        Some(guard)
    } else {
        None
    };
    let mut value = String::new();
    std::io::BufReader::new(&tty).read_line(&mut value)?;
    drop(restore);
    if secret {
        writeln!(tty)?;
    }
    Ok(value.trim_end_matches(['\r', '\n']).to_string())
}

pub async fn login(
    email: Option<String>,
    name: Option<String>,
    server: String,
    password_stdin: bool,
    no_service: bool,
) -> Result<()> {
    let root = std::path::absolute(paths::root())?;
    paths::check_socket_path(&root.join("run/broker.sock")).map_err(anyhow::Error::msg)?;
    let _lock = lock(&root)?;
    let remembered = read_account(&root)?;
    let previous = remembered.as_ref();
    check_owner(&root, previous)?;
    let server = normalize_server(&server)?;
    let email = match email {
        Some(s) => s,
        None => line("Sync account email: ", false)?,
    }
    .trim()
    .to_lowercase();
    let name = name
        .or_else(|| previous.as_ref().map(|a| a.name.clone()))
        .unwrap_or_else(|| format!("core-{:010x}", rand::random::<u64>() & 0xffffffffff));
    texo_proto::validate_remote_name(&name).map_err(anyhow::Error::msg)?;
    ensure!(
        !name.starts_with("mac-"),
        "The mac- prefix is reserved for the desktop App; use another name for standalone Core, such as core-mini"
    );
    if let Some(old) = previous.filter(|_| root.join("relay.json").exists()) {
        ensure!(
            old.email == email && old.server == server && old.name == name,
            "This Core already belongs to another account or name; run texo logout before signing in again"
        );
    }
    let previous = previous.filter(|a| a.email == email && a.server == server && a.name == name);
    let password = Zeroizing::new(if password_stdin {
        ensure!(
            !std::io::stdin().is_terminal(),
            "--password-stdin requires piped input; omit it for interactive input"
        );
        let mut input = String::new();
        std::io::stdin().lock().read_line(&mut input)?;
        input.trim_end_matches(['\r', '\n']).to_string()
    } else {
        line("Sync account password: ", true)?
    });
    let (auth, kek) = derive(password.as_bytes(), &email)?;
    drop(password);
    let instance = previous
        .as_ref()
        .map(|a| a.instance.clone())
        .unwrap_or_else(|| format!("{:032x}", rand::random::<u128>()));
    let mut account = Account {
        email,
        server: server.clone(),
        name,
        instance,
        registered: previous.as_ref().is_some_and(|a| a.registered),
    };
    let api = Api::new(server)?;
    let signed_in = api
        .post(
            "/v1/login",
            None,
            json!({"email":account.email,"auth_hash":B64.encode(&*auth)}),
        )
        .await?;
    let full_token = Zeroizing::new(
        signed_in["token"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("Login response has no token")?
            .to_string(),
    );
    let result = async {
        let key = open(&*kek, signed_in["wrapped_key"].as_str().context("Login response has no wrapped_key")?, b"coai-vault-key/v1")?;
        ensure!(key.len() == 32, "Invalid account key length");
        // Persist the enrollment identity before publishing, so interrupted setup can retry.
        secure_write(&root.join("core-account.json"), &serde_json::to_vec(&account)?)?;
        let enrolled = api.post("/v1/relay/enroll", Some(&full_token), json!({"name":account.name})).await?;
        let host_token = Zeroizing::new(enrolled["token"].as_str().filter(|s| !s.is_empty()).context("Enrollment response has no token")?.to_string());
        let install = async {
            api.publish(&full_token, &key, &account, account.registered, &root, &std::env::current_exe()?).await?;
            account.registered = true;
            secure_write(&root.join("core-account.json"), &serde_json::to_vec(&account)?)?;
            let channel_key = hkdf(&key, b"texo-relay/v1", account.name.as_bytes());
            let old = std::fs::read(root.join("relay.json")).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok());
            secure_write(&root.join("relay.json"), &serde_json::to_vec(&json!({
                "server":account.server,"name":account.name,"token":host_token.as_str(),
                "key":B64.encode(&*channel_key),"generation":format!("core-{:032x}", rand::random::<u128>())
            }))?)?;
            if let Some(token) = old.as_ref().and_then(|v| v["token"].as_str()) {
                if let Err(e) = api.revoke(token).await { eprintln!("Failed to revoke old relay authorization: {e}"); }
            }
            Ok::<_, anyhow::Error>(())
        }.await;
        if install.is_err() { let _ = api.revoke(&host_token).await; }
        if install.is_ok() {
            match api.post("/v1/network/enroll",Some(&full_token),json!({"name":account.name,"instance":account.instance})).await {
                Ok(enrolled)=>{
                    use sha2::Digest as _;
                    let token=enrolled["token"].as_str().context("Virtual network enrollment has no credentials")?;
                    let config=crate::network::Config{server:account.server.clone(),token:token.into(),name:account.name.clone(),device:enrolled["device"].as_str().context("Network device identity is missing")?.into(),hostname:enrolled["hostname"].as_str().context("Network device name is missing")?.into(),generation:format!("{:x}",sha2::Sha256::digest(token.as_bytes()))};
                    crate::network::save_config(&config)?;
                }
                Err(_)=>eprintln!("Virtual network service is not ready yet; existing remote connections remain available"),
            }
        }
        install
    }.await;
    if let Err(e) = api.revoke(&full_token).await {
        eprintln!("Failed to revoke temporary login authorization: {e}");
    }
    result?;
    if crate::network::load().is_ok() && !crate::network_service::ready() {
        // The account token has already been revoked. Only the OS installer is
        // elevated; it receives no vault, login token, or account credentials.
        crate::network_service::install(None).await.context("Account signed in; initial virtual network system authorization is incomplete; run texo network install to retry")?;
    }
    reload(true).await?;
    println!(
        "Added {} to the server list for {}. Other devices can connect after signing in to the same account and syncing.",
        account.name, account.email
    );
    if !no_service {
        crate::core_service::run(crate::core_service::Action::Install)
            .await
            .context(
                "Account joined and current broker started; background service installation failed; retry texo service install",
            )?;
    }
    Ok(())
}

async fn reload(start: bool) -> Result<()> {
    let client = if start {
        Some(Client::connect().await?)
    } else {
        Client::connect_existing().await
    };
    if let Some(mut client) = client {
        ensure!(
            matches!(client.request(Request::ReloadRelay).await?, Response::Ok),
            "Broker did not accept relay configuration; upgrade Core"
        );
    }
    Ok(())
}

pub async fn logout() -> Result<()> {
    let root = paths::root();
    let _lock = lock(&root)?;
    let Some(account) = read_account(&root)? else {
        println!("Standalone Core is not signed in.");
        return Ok(());
    };
    check_owner(&root, Some(&account))?;
    crate::network::logout().await?;
    if let Ok(bytes) = std::fs::read(root.join("relay.json")) {
        let host: Value = serde_json::from_slice(&bytes)?;
        let token = host["token"].as_str().context("Relay configuration has no token")?;
        // If revocation fails, retain credentials so retry can finish instead of losing the handle.
        Api::new(normalize_server(&account.server)?)?
            .revoke(token)
            .await
            .context("Logout incomplete; authorization configuration retained for retry")?;
        std::fs::remove_file(root.join("relay.json"))?;
    }
    reload(false).await?;
    // Remember the non-secret registration identity so re-login reuses this host,
    // while absence of relay.json means it has no active authorization.
    println!("Signed out and stopped relay access; existing sessions retained. Offline record remains in the server list and can be removed in the client.");
    Ok(())
}

pub async fn status() -> Result<()> {
    if let Some(account) = read_account(&paths::root())? {
        println!(
            "Enrolled account: {}\nServer: {}\nSync service: {}",
            account.email, account.name, account.server
        );
        println!(
            "Relay configuration: {} (check online status on the connecting device)",
            if paths::root().join("relay.json").exists() {
                "Saved"
            } else {
                "Not signed in; run texo login"
            }
        );
    } else {
        println!("Standalone Core is not signed in.");
    }
    println!("Data directory: {}", paths::root().display());
    if let Some(mut client) = Client::connect_existing().await {
        let hello = client.hello().await.context("Broker did not return a version")?;
        println!("Broker: running, build {}, PID {}", hello.build, hello.pid);
    } else {
        println!("Broker: not running");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn lost_replica_receipt_retries_the_durable_event_and_only_reads_its_key() -> Result<()> { lost_receipt(false).await }
    #[tokio::test]
    async fn old_epoch_outbox_is_rebased_before_publishing() -> Result<()> { lost_receipt(true).await }
    async fn lost_receipt(rebase: bool) -> Result<()> {
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let address = listener.local_addr()?;
        let peer = tokio::spawn(async move {
            let mut saved = Value::Null;
            for step in 0..if rebase {6} else {7} {
                let (stream, _) = listener.accept().await.unwrap();
                let mut stream = BufReader::new(stream);
                let mut first = String::new();stream.read_line(&mut first).await.unwrap();
                let mut length = 0;
                loop {
                    let mut header = String::new();stream.read_line(&mut header).await.unwrap();
                    if header == "\r\n" { break; }
                    if let Some(n) = header.to_lowercase().strip_prefix("content-length:") { length=n.trim().parse::<usize>().unwrap(); }
                }
                let mut body=vec![0;length];stream.read_exact(&mut body).await.unwrap();
                let request:Value=if body.is_empty() {Value::Null} else {serde_json::from_slice(&body).unwrap()};
                let (status,response)=if step==0 || step==3 {
                    assert!(first.starts_with("GET /sync/v2/replica/state "));
                    (200,json!({"epoch":if rebase && step==3 {2} else {1}}))
                } else if step==1 || step==if rebase {4} else {5} {
                    assert!(first.starts_with("POST /sync/v2/replica/keys "));
                    assert_eq!(request["keys"].as_array().unwrap().len(),1);
                    let heads=if step==1 {vec![]} else {vec![json!({"id":saved["id"],"box":saved["box"],"retired":false})]};
                    (200,json!({"records":[{"id":request["keys"][0],"heads":heads}]}))
                } else {
                    assert!(first.starts_with("POST /sync/v2/replica/push "));
                    let event=request["mutations"][0].clone();
                    if step==2 {saved=event.clone();(500,json!({"error":"lost receipt"}))}
                    else {
                        if !rebase && step==4 {assert_eq!(event,saved,"retry must preserve ID, nonce and parents");}
                        if step==if rebase {5} else {6} {assert_eq!(event["parents"],json!([saved["id"]]));if rebase {assert_ne!(event["id"],saved["id"]);}}
                        (200,json!({"acked":[event["id"]]}))
                    }
                };
                let body=serde_json::to_vec(&response).unwrap();
                stream.get_mut().write_all(format!("HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len()).as_bytes()).await.unwrap();
                stream.get_mut().write_all(&body).await.unwrap();
            }
        });
        let api=Api::new(format!("http://{address}/sync"))?;
        let account=Account {email:"test@example.test".into(),server:api.base.clone(),name:"core-fixture".into(),instance:"fixture".into(),registered:false};
        let root=std::env::temp_dir().join(format!("core-replica-{:032x}",rand::random::<u128>()));
        assert!(api.publish("test-token",&[5;32],&account,false,&root,Path::new("/tmp/texo")).await.is_err());
        assert_eq!(std::fs::read_dir(root.join("sync-outbox"))?.count(),1);
        api.publish("test-token",&[5;32],&account,false,&root,Path::new("/tmp/texo")).await?;
        assert_eq!(std::fs::read_dir(root.join("sync-outbox"))?.count(),0);
        peer.await?;std::fs::remove_dir_all(root)?;Ok(())
    }

    #[tokio::test]
    #[ignore = "requires built Core and loopback coai-sync binaries"]
    async fn standalone_login_relay_logout_and_relogin() -> Result<()> {
        use std::process::{Command, Stdio};
        let executable = std::env::var("TEXO_CORE_TEST_BIN")?;
        let sync = std::env::var("COAI_SYNC_TEST_BIN")?;
        let temp = tempfile::Builder::new()
            .prefix("texo-core-")
            .tempdir_in("/tmp")?;
        let host = temp.path().join("host");
        let client = temp.path().join("client");
        std::fs::create_dir_all(&host)?;
        std::fs::create_dir_all(&client)?;
        let listener = std::net::TcpListener::bind("127.0.0.1:0")?;
        let address = listener.local_addr()?;
        drop(listener);
        let server = format!("http://{address}");
        let log = File::create(temp.path().join("sync.log"))?;
        let process = Command::new(sync)
            .env("COAI_SYNC_BIND", address.to_string())
            .env(
                "COAI_SYNC_DB",
                format!("sqlite://{}", temp.path().join("sync.db").display()),
            )
            .stdout(log.try_clone()?)
            .stderr(log)
            .spawn()?;
        struct Cleanup {
            child: std::process::Child,
            executable: String,
            host: std::path::PathBuf,
            client: std::path::PathBuf,
            session: Option<String>,
            service: bool,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let run = |root: &Path, args: &[&str]| {
                    let _ = Command::new(&self.executable)
                        .args(args)
                        .env("TEXO_HOME", root)
                        .output();
                };
                if self.service {
                    run(&self.host, &["service", "uninstall"]);
                }
                if let Some(id) = &self.session {
                    run(&self.host, &["kill", id]);
                }
                run(&self.host, &["broker-stop"]);
                run(&self.client, &["broker-stop"]);
                let _ = self.child.kill();
                let _ = self.child.wait();
            }
        }
        let mut cleanup = Cleanup {
            child: process,
            executable: executable.clone(),
            host: host.clone(),
            client: client.clone(),
            session: None,
            service: false,
        };
        let api = Api::new(server.clone())?;
        for i in 0..100 {
            if api
                .request(reqwest::Method::GET, "/healthz", None, None)
                .await
                .is_ok()
            {
                break;
            }
            ensure!(i < 99, "test sync service did not start");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let password = "fixture password for standalone core";
        let (auth, kek) = derive(password.as_bytes(), "core@example.test")?;
        let vault_key = [42u8; 32];
        let nonce = [7u8; 12];
        let mut wrapped = nonce.to_vec();
        wrapped.extend(
            Aes256Gcm::new_from_slice(&*kek)
                .unwrap()
                .encrypt(
                    Nonce::from_slice(&nonce),
                    Payload {
                        msg: &vault_key,
                        aad: b"coai-vault-key/v1",
                    },
                )
                .unwrap(),
        );
        let registered = api.post("/v1/register", None, json!({"email":"core@example.test", "auth_hash":B64.encode(&*auth), "wrapped_key":B64.encode(wrapped)})).await?;
        let full = registered["token"].as_str().unwrap();
        let cli = |root: &Path, args: &[&str], input: Option<&str>| -> Result<String> {
            let mut child = Command::new(&executable)
                .args(args)
                .env("TEXO_HOME", root)
                .env("TEXO_RELAY_ONLY", "1")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()?;
            if let Some(input) = input {
                child.stdin.take().unwrap().write_all(input.as_bytes())?;
            }
            let output = child.wait_with_output()?;
            ensure!(
                output.status.success(),
                "ctx {:?}: {}",
                args,
                String::from_utf8_lossy(&output.stderr)
            );
            Ok(String::from_utf8(output.stdout)?)
        };
        let args = [
            "login",
            "--email",
            " Core@Example.Test ",
            "--name",
            "core-fixture",
            "--server",
            &server,
            "--password-stdin",
            "--no-service",
        ];
        ensure!(
            cli(&host, &args, Some("wrong\n")).is_err(),
            "wrong password accepted"
        );
        ensure!(
            !host.join("relay.json").exists(),
            "wrong password wrote authorization"
        );
        cli(&host, &args, Some(password))?;
        for i in 0..100 {
            let (_, online) = api
                .request(reqwest::Method::GET, "/v1/relay/hosts", Some(full), None)
                .await?;
            if online["online"]
                .as_array()
                .unwrap()
                .contains(&json!("core-fixture"))
            {
                break;
            }
            ensure!(i < 99, "host never appeared online");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let channel_key = hkdf(&vault_key, b"texo-relay/v1", b"core-fixture");
        secure_write(
            &client.join("relay-client.json"),
            &serde_json::to_vec(&json!({
                "server":server,"token":full,"keys":{"core-fixture":B64.encode(&*channel_key)}
            }))?,
        )?;
        cli(
            &client,
            &["remote", "add", "peer", "core-fixture", "--relay"],
            None,
        )?;
        cli(&client, &["--remote", "peer", "ls"], None)?;
        let id = cli(
            &client,
            &["--remote", "peer", "new", "--", "/bin/cat"],
            None,
        )?
        .trim()
        .to_string();
        cleanup.session = Some(id.clone());
        let mut broker = Client::connect_socket(&host.join("run/broker.sock")).await?;
        let mut pid_before = broker.hello().await.context("no broker identity")?.pid;
        if std::env::var_os("TEXO_CORE_TEST_SERVICE").is_some() {
            cleanup.service = true;
            cli(&host, &["service", "install"], None)?;
            cli(&host, &["service", "status"], None)?;
            cli(&host, &["broker-stop"], None)?;
            // connect_socket never starts a broker: only the OS service can restore it.
            let restored = tokio::time::timeout(Duration::from_secs(15), async {
                loop {
                    if let Ok(mut candidate) =
                        Client::connect_socket(&host.join("run/broker.sock")).await
                    {
                        if let Some(hello) = candidate.hello().await {
                            if hello.pid != pid_before {
                                break (candidate, hello.pid);
                            }
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            })
            .await
            .context("OS service did not restore the broker")?;
            broker = restored.0;
            pid_before = restored.1;
        }
        let id_key = entry_id(&vault_key, "core-fixture");
        let (code, vault) = api.request(reqwest::Method::POST,"/v2/replica/keys",Some(full),Some(json!({"keys":[id_key]}))).await?;
        assert_eq!(code, 200);
        let entry = &vault["records"][0]["heads"][0];
        let content_key = hkdf(&vault_key, b"coai-context/web-vault/v1", b"entry");
        let record: Value = serde_json::from_slice(&open(
            &*content_key,
            entry["box"].as_str().unwrap(),
            id_key.as_bytes(),
        )?)?;
        assert_eq!(record["host"], "relay:core-fixture");
        assert_eq!(record["texoHome"], json!(std::path::absolute(&host)?));
        assert!(!host.join("web-vault.key").exists());
        assert!(!host.join("relay-client.json").exists());
        let old: Value = serde_json::from_slice(&std::fs::read(host.join("relay.json"))?)?;
        let (status, _) = api
            .request(
                reqwest::Method::GET,
                "/v1/vault",
                old["token"].as_str(),
                None,
            )
            .await?;
        assert_eq!(status, 401, "host token must not read the account vault");
        cli(&host, &["logout"], None)?;
        ensure!(
            !host.join("relay.json").exists(),
            "logout left host credentials"
        );
        for i in 0..100 {
            let (_, online) = api
                .request(reqwest::Method::GET, "/v1/relay/hosts", Some(full), None)
                .await?;
            if online["online"].as_array().unwrap().is_empty() {
                break;
            }
            ensure!(i < 99, "logout left a relay connection");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        ensure!(
            cli(&host, &["ls"], None)?.contains(&id),
            "logout lost the active session"
        );
        assert_eq!(broker.hello().await.unwrap().pid, pid_before);
        cli(&host, &args, Some(password))?;
        assert_eq!(read_account(&host)?.unwrap().name, "core-fixture");
        cli(&host, &["logout"], None)?;
        Ok(())
    }

    #[test]
    fn account_derivation_matches_swift_argon_vector() {
        let (auth, kek) = derive(b"correct horse battery staple", "tester@example.com").unwrap();
        let master = [0x46, 0xa8, 0x5f, 0xbb, 0x4b, 0x96, 0x21, 0x47, 0x6c, 0xae, 0x2d, 0x50, 0x0a, 0xa7, 0x15, 0x99, 0xa7, 0x7c, 0x9c, 0xec, 0x2c, 0x1b, 0x00, 0xf0, 0xfe, 0x9c, 0x6b, 0x5b, 0x83, 0xae, 0xd1, 0xcd];
        assert_eq!(*auth, *hkdf(&master, b"coai-sync/v1", b"auth"));
        assert_eq!(*kek, *hkdf(&master, b"coai-sync/v1", b"wrap"));
    }

    #[test]
    fn published_record_uses_swift_golden_id_and_preserves_opaque_entries() {
        let golden: Value = serde_json::from_str(include_str!(
            "../../../test-fixtures/sync-write-golden.json"
        ))
        .unwrap();
        let key = B64.decode(golden["vaultKey"].as_str().unwrap()).unwrap();
        assert_eq!(entry_id(&key, "core"), golden["entryIDs"]["remote"]);
        let blob = B64.encode(golden["container"].as_str().unwrap());
        let old: Value = serde_json::from_str(golden["container"].as_str().unwrap()).unwrap();
        let a = Account {
            email: "x@example.com".into(),
            server: "https://example.com".into(),
            name: "core".into(),
            instance: "test-core".into(),
            registered: false,
        };
        let updated = update_container(
            Some(&blob),
            &key,
            &a,
            false,
            Path::new("/tmp/core"),
            Path::new("/tmp/texo"),
        )
        .unwrap();
        assert_eq!(updated["entries"][0], old["entries"][0]);
        let new = &updated["entries"][1];
        let entry = hkdf(&key, b"coai-context/web-vault/v1", b"entry");
        let plain = open(
            &*entry,
            new["box"].as_str().unwrap(),
            new["id"].as_str().unwrap().as_bytes(),
        )
        .unwrap();
        let record: Value = serde_json::from_slice(&plain).unwrap();
        assert_eq!(record["relayName"], "core");
        assert_eq!(record["desktop"], false);
        let blob = B64.encode(serde_json::to_vec(&updated).unwrap());
        let stranger = Account {
            instance: "another-core".into(),
            ..a
        };
        assert!(
            update_container(
                Some(&blob),
                &key,
                &stranger,
                false,
                Path::new("/tmp/core"),
                Path::new("/tmp/texo")
            )
            .is_err()
        );
        let a = Account {
            instance: "test-core".into(),
            ..stranger
        };
        assert!(
            update_container(
                Some(&blob),
                &key,
                &a,
                true,
                Path::new("/tmp/core"),
                Path::new("/tmp/texo")
            )
            .is_ok()
        );
        assert!(open(&*entry, new["box"].as_str().unwrap(), b"wrong-id").is_err());
    }

    #[test]
    fn refuses_unsupported_vault_and_insecure_server() {
        let a = Account {
            email: "x@example.com".into(),
            server: "https://example.com".into(),
            name: "core".into(),
            instance: "test-core".into(),
            registered: false,
        };
        let blob = B64.encode(br#"{"version":2,"entries":[]}"#);
        assert!(
            update_container(
                Some(&blob),
                &[0; 32],
                &a,
                false,
                Path::new("/tmp"),
                Path::new("/tmp/texo")
            )
            .is_err()
        );
        for url in [
            "http://example.com",
            "https://user:pass@example.com",
            "https://example.com/#x",
            "https://example.com/?token=x",
        ] {
            assert!(normalize_server(url).is_err());
        }
        assert_eq!(
            normalize_server("https://example.com/sync/").unwrap(),
            "https://example.com/sync"
        );
    }

    #[test]
    fn atomic_credentials_and_desktop_isolation() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("relay.json");
        secure_write(&path, b"first").unwrap();
        secure_write(&path, b"second").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"second");
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert!(check_owner(dir.path(), None).is_err());
        let lock1 = lock(dir.path()).unwrap();
        assert!(lock(dir.path()).is_err());
        drop(lock1);
        assert!(lock(dir.path()).is_ok());
    }
}
