use crate::{
    config::{Config, LspConfig},
    rpc::Process,
    tools,
};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::Path, sync::Arc};
use tokio::sync::Mutex;
struct Client {
    rpc: Process,
    opened: BTreeMap<String, i64>,
    capabilities: Value,
}
#[derive(Clone, Default)]
pub struct Servers {
    clients: BTreeMap<String, Arc<Mutex<Option<Client>>>>,
}
impl Servers {
    pub fn new(config: &Config) -> Self {
        Self {
            clients: config
                .lsp_servers
                .keys()
                .map(|name| (name.clone(), Arc::new(Mutex::new(None))))
                .collect(),
        }
    }
    pub async fn refresh(&self) -> Result<()> {
        for slot in self.clients.values() {
            let mut slot = slot.lock().await;
            let Some(client) = slot.as_mut() else {
                continue;
            };
            for uri in client.opened.keys().cloned().collect::<Vec<_>>() {
                let path = reqwest::Url::parse(&uri)?
                    .to_file_path()
                    .map_err(|_| anyhow::anyhow!("Invalid file URI"))?;
                if let Ok(text) = std::fs::read_to_string(path) {
                    let version = client.opened.get_mut(&uri).unwrap();
                    *version += 1;
                    client.rpc.notify("textDocument/didChange",json!({"textDocument":{"uri":uri,"version":version},"contentChanges":[{"text":text}]})).await?;
                } else {
                    client
                        .rpc
                        .notify("textDocument/didClose", json!({"textDocument":{"uri":uri}}))
                        .await?;
                    client.opened.remove(&uri);
                }
            }
        }
        Ok(())
    }
    pub async fn execute(&self, root: &Path, config: &Config, args: &Value) -> Result<Value> {
        self.refresh().await?;
        let name = args["server"].as_str().context("Missing LSP server name")?;
        let setup = config
            .lsp_servers
            .get(name)
            .context("LSP server is not configured")?;
        let mut slot = self
            .clients
            .get(name)
            .context("Unknown LSP server")?
            .lock()
            .await;
        if slot.as_ref().is_some_and(|c| c.rpc.pending) {
            *slot = None;
        }
        if slot.is_none() {
            *slot = Some(Client::start(root, setup, config).await?);
        }
        let client = slot.as_mut().unwrap();
        let path = tools::resolve(root, args["path"].as_str().context("Missing path")?, false)?;
        let uri = reqwest::Url::from_file_path(&path)
            .map_err(|_| anyhow::anyhow!("Invalid file URI"))?
            .to_string();
        let content = std::fs::read_to_string(&path)?;
        if content.len() > 512 * 1024 {
            bail!("LSP document exceeds 512 KiB");
        }
        let language = args["language"].as_str().context("Missing language ID")?;
        if !setup.languages.iter().any(|l| l == language) {
            bail!("Language is not allowed for this LSP server");
        }
        if let Some(version) = client.opened.get_mut(&uri) {
            *version += 1;
            client.rpc.notify("textDocument/didChange",json!({"textDocument":{"uri":uri,"version":version},"contentChanges":[{"text":content}]})).await?;
        } else {
            client.rpc.notify("textDocument/didOpen",json!({"textDocument":{"uri":uri,"languageId":language,"version":1,"text":content}})).await?;
            client.opened.insert(uri.clone(), 1);
        }
        let line = args["line"].as_u64().unwrap_or(0);
        let character = args["character"].as_u64().unwrap_or(0);
        let mut params =
            json!({"textDocument":{"uri":uri},"position":{"line":line,"character":character}});
        let action = args["action"].as_str().context("Missing LSP action")?;
        let method = match action {
            "hover" => "textDocument/hover",
            "definition" => "textDocument/definition",
            "symbols" => "textDocument/documentSymbol",
            "references" => {
                params["context"] = json!({"includeDeclaration":true});
                "textDocument/references"
            }
            "rename" => {
                params["newName"] = args["new_name"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .context("Missing new name")?
                    .into();
                "textDocument/rename"
            }
            "code_actions" => {
                params = json!({"textDocument":{"uri":uri},"range":{"start":{"line":line,"character":character},"end":{"line":args["end_line"].as_u64().unwrap_or(line),"character":args["end_character"].as_u64().unwrap_or(character)}},"context":{"diagnostics":[],"only":["refactor","quickfix"]}});
                "textDocument/codeAction"
            }
            "diagnostics" => {
                if client.capabilities.get("diagnosticProvider").is_none() {
                    bail!(
                        "Server has no pull diagnostics; use a server with diagnosticProvider support"
                    );
                }
                "textDocument/diagnostic"
            }
            _ => bail!("Unknown LSP action"),
        };
        let result = client.rpc.request(method, params).await?;
        // Validate the document sent to the server without checkpointing the project.
        // Other affected paths are captured by the fixed proposal and checked on apply.
        if matches!(action, "rename" | "code_actions")
            && (tools::resolve(root, args["path"].as_str().unwrap(), false)? != path
                || std::fs::read_to_string(&path)? != content)
        {
            bail!(
                "Document changed during language-server request: {}",
                path.display()
            );
        }
        let proposal = if action == "rename" && !result.is_null() {
            Some(crate::refactor::prepare(root, &result, &client.opened)?)
        } else {
            None
        };
        let mut actions = vec![];
        if action == "code_actions" {
            for mut item in result.as_array().cloned().unwrap_or_default() {
                if item.get("edit").is_none()
                    && item.get("data").is_some()
                    && client.capabilities["codeActionProvider"]["resolveProvider"] == true
                {
                    item = client.rpc.request("codeAction/resolve", item).await?;
                    if std::fs::read_to_string(&path)? != content {
                        bail!(
                            "Document changed during language-server request: {}",
                            path.display()
                        );
                    }
                }
                if item.get("disabled").is_some() {
                    continue;
                }
                if let Some(edit) = item.get("edit") {
                    let proposal = crate::refactor::prepare(root, edit, &client.opened)?;
                    actions.push(json!({"title":item["title"],"proposal":proposal,"command_not_executed":item.get("command").is_some()}));
                }
            }
        }
        Ok(
            json!({"ok":true,"result":result,"proposal":proposal,"actions":actions,"published_diagnostics":client.rpc.diagnostics.get(&uri),"edits_applied":false}),
        )
    }
}
impl Client {
    async fn start(root: &Path, setup: &LspConfig, config: &Config) -> Result<Self> {
        let mut rpc = Process::start(root, &setup.command, &setup.args, &config.sandbox)?;
        let root_uri = reqwest::Url::from_directory_path(root)
            .map_err(|_| anyhow::anyhow!("Invalid root URI"))?
            .to_string();
        let initialized=rpc.request("initialize",json!({"processId":std::process::id(),"clientInfo":{"name":"texo-agent","version":env!("CARGO_PKG_VERSION")},"rootUri":root_uri,"capabilities":{"general":{"positionEncodings":["utf-16"]},"workspace":{"configuration":true,"applyEdit":false,"workspaceEdit":{"documentChanges":true,"resourceOperations":["create","rename","delete"],"failureHandling":"transactional","changeAnnotationSupport":{"groupsOnLabel":true}}},"textDocument":{"diagnostic":{"dynamicRegistration":false}}},"workspaceFolders":[{"uri":root_uri,"name":"workspace"}]})).await?;
        if initialized["capabilities"]["positionEncoding"]
            .as_str()
            .is_some_and(|e| e != "utf-16")
        {
            bail!("LSP server must negotiate UTF-16 positions");
        }
        rpc.notify("initialized", json!({})).await?;
        Ok(Self {
            rpc,
            opened: BTreeMap::new(),
            capabilities: initialized["capabilities"].clone(),
        })
    }
}
