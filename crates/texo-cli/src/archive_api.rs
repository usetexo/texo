//! Archive transport. Account layout/document mutations remain in the native
//! owning Model. Without that host only broker inventory/transcripts are read;
//! frozen workspaces.json is never a substitute account layout.
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::path::Path;

async fn broker(run: &Path, machine: &str, request: Value) -> Result<Value> {
    let socket=crate::serve::socket_for(run,machine)?;
    let reply=tokio::time::timeout(std::time::Duration::from_secs(8),
        crate::serve::ask(&socket,&serde_json::to_vec(&request)?)).await??;
    let value:Value=serde_json::from_str(&reply)?;
    ensure!(value["res"]!="error", "{}",value["message"].as_str().unwrap_or("Source request failed"));
    Ok(value)
}
async fn inventory(run: &Path, reason: &str) -> Result<Value> {
    let mut items=vec![];
    let mut unavailable=vec![];
    let mut available=vec![];
    for machine in crate::serve::machines(run) {
        match broker(run,&machine,json!({"seq":1,"req":"list_sessions","include_archived":true})).await {
            Ok(value)=> {
                available.push(machine.clone());
                let sessions:Vec<texo_proto::model::Session>=serde_json::from_value(value["sessions"].clone())?;
                for s in sessions.iter().filter(|s|s.archived) {
                    let docs:Vec<Value>=sessions.iter().filter(|d|!d.archived && d.parent.as_ref()==Some(&s.id))
                        .filter(|d|matches!(d.kind,texo_proto::model::SessionKind::Web{..}))
                        .map(|d|json!({"id":format!("session:{}",d.id),"key":format!("{machine}/{}",d.id),
                            "title":d.display_name(),"saved":true,"url":"","workspace":null})).collect();
                    items.push(json!({"key":format!("{machine}/{}",s.id),"session":s.id,"machine":machine,
                        "name":s.display_name(),"archived":true,"created":s.created_at,"kind":s.kind.tag(),
                        "workspace":null,"folderID":null,"workspaceName":null,"note":"","documents":docs,
                        "connected":true,"pending":false,"managed":false}));
                }
            },
            Err(error)=>unavailable.push(json!({"machine":machine,"message":format!("{error:#}")})),
        }
    }
    items.sort_by(|a,b|b["created"].as_u64().cmp(&a["created"].as_u64()).then(a["key"].as_str().cmp(&b["key"].as_str())));
    Ok(json!({"outcome":"read","items":items,"layoutAvailable":false,"unavailable":unavailable,"availableMachines":available,
        "message":format!("Archive management requires a local account host that supports archive commands; showing records from the actual source only. {reason}")}))
}
async fn transcript(run:&Path,key:&str,epoch:Option<&str>,before:Option<u64>)->Result<Value> {
    let (machine,id)=key.split_once('/').context("Archive target has no machine")?;
    let list=broker(run,machine,json!({"seq":1,"req":"list_sessions","include_archived":true})).await?;
    let session=list["sessions"].as_array().context("Invalid session list")?.iter().find(|s|s["id"]==id).context("Original session does not exist")?;
    ensure!(session["archived"]==true,"Original session is no longer archived");
    if session["kind"]=="agent_stream" {
        let response=broker(run,machine,json!({"seq":1,"req":"read_agent_history","session":id,"epoch":epoch,"before":before})).await?;
        ensure!(response["res"]=="agent_history" && response["session"]==id,"Original history response source does not match");
        let page=&response["page"];
        ensure!(epoch.is_none_or(|expected|page["epoch"]==expected),"History source changed; read it again");
        return project_history(key,page);
    }
    let reply=broker(run,machine,json!({"seq":1,"req":"transcript","session":id,"limit":200})).await?;
    ensure!(reply["res"]=="transcript","Source did not return a conversation");
    let rows:Vec<Value>=reply["turns"].as_array().context("Conversation response is incomplete")?.iter().enumerate().map(|(i,t)|{
        let mut text=t["text"].as_str().unwrap_or("").to_string();
        for tool in t["tools"].as_array().into_iter().flatten() {text.push_str(&format!("\n{}：{}",tool["name"].as_str().unwrap_or(""),tool["summary"].as_str().unwrap_or("")));}
        json!({"id":i.to_string(),"role":if t["role"]=="user" {"You"} else {"Agent"},"text":text})
    }).collect();
    Ok(json!({"outcome":"read","target":key,"rows":rows,"source":"Conversation saved on the source machine (up to 200 turns); Agent was not started"}))
}
fn project_history(key:&str,page:&Value)->Result<Value> {
    let rows:Vec<Value>=page["events"].as_array().context("History pagination is incomplete")?.iter().filter_map(|event|{
        let kind=event["type"].as_str()?;
        if !["user_message","assistant_message","reasoning","tool_started","tool_completed","tool_output","notice","turn_failed"].contains(&kind) {return None;}
        let text=[event["text"].as_str().or(event["message"].as_str()),event["name"].as_str(),event["summary"].as_str(),event["output"].as_str()]
            .into_iter().flatten().filter(|text|!text.is_empty()).collect::<Vec<_>>().join("\n");
        if text.is_empty(){return None;}
        Some(json!({"id":event["seq"].to_string(),"role":if kind=="user_message" {"You"}else{"Agent"},"text":text}))
    }).collect();
    Ok(json!({"outcome":"read","target":key,"rows":rows,"source":"Event log saved on the source machine; Agent was not connected or started","epoch":page["epoch"],"before":page["before"]}))
}
///
///
///
///
fn page(mut value: Value, limit: Option<usize>, before: Option<&Value>, budget: usize) -> Result<Value> {
    let paging = limit.is_some() || before.is_some();
    let Some(items) = value.get_mut("items").and_then(Value::as_array_mut) else { return Ok(value) };
    let mut items = std::mem::take(items);
    if !paging {
        value["items"] = Value::Array(items);
        if serde_json::to_vec(&value)?.len() <= budget {
            return Ok(value);
        }
        items = value["items"].as_array_mut().map(std::mem::take).unwrap_or_default();
    }
    let created = |item: &Value| item.get("created").and_then(Value::as_f64).unwrap_or(f64::NEG_INFINITY);
    let key = |item: &Value| item.get("key").and_then(Value::as_str).unwrap_or("").to_string();
    items.sort_by(|a, b| created(b).total_cmp(&created(a)).then_with(|| key(a).cmp(&key(b))));
    if let Some(cursor) = before {
        let at = cursor.get("created").and_then(Value::as_f64).context("Archive cursor is missing created")?;
        let after = cursor.get("key").and_then(Value::as_str).context("Archive cursor is missing key")?.to_string();
        items.retain(|item| created(item) < at || (created(item) == at && key(item) > after));
    }
    let limit = limit.unwrap_or(usize::MAX).max(1);
    value["items"] = json!([]);
    value["next"] = json!({"created": f64::MAX, "key": "x".repeat(256)});
    let mut used = serde_json::to_vec(&value)?.len();
    let total = items.len();
    let mut kept = Vec::new();
    for item in items {
        if kept.len() >= limit {
            break;
        }
        let size = serde_json::to_vec(&item)?.len() + 1;
        if !kept.is_empty() && used + size > budget {
            break;
        }
        used += size;
        kept.push(item);
    }
    let next = (kept.len() < total)
        .then(|| kept.last().map(|last| json!({"created": last["created"], "key": last["key"]})))
        .flatten()
        .unwrap_or(Value::Null);
    value["items"] = Value::Array(kept);
    value["next"] = next;
    Ok(value)
}

pub(crate) async fn call(run:&Path,body:&[u8])->(u16,Vec<u8>) {
    let result:Result<Value>=async {
        ensure!(body.len()<=1_048_576,"Archive command is too large");
        let mut request:Value=serde_json::from_slice(body)?;
        let action=request["action"].as_str().context("Archive action is missing")?.to_string();
        ensure!(["list","prepare","execute","query","history"].contains(&action.as_str()),"Unsupported archive action");
        let object=request.as_object_mut().context("Archive command must be an object")?;
        object.insert("op".into(),json!("archives"));
        let native=tokio::task::spawn_blocking(move||crate::layout_ops::exchange(&request,action=="execute")).await?;
        match native {
            Ok(value)=>Ok(value),
            Err(error) if body.len()<65536=> {
                let request:Value=serde_json::from_slice(body)?;
                match request["action"].as_str() {
                    Some("list")=>inventory(run,&format!("{error:#}")).await,
                    Some("history")=>transcript(run,request["target"].as_str().context("Archive target is missing")?,request["epoch"].as_str(),request["before"].as_u64()).await,
                    _=>Err(error),
                }
            },
            Err(error)=>Err(error),
        }
    }.await;
    let result=result.and_then(|value| {
        let Ok(request)=serde_json::from_slice::<Value>(body) else {return Ok(value)};
        if request["action"]!="list" {return Ok(value)}
        let limit=request.get("limit").and_then(Value::as_u64).map(|n| n.min(usize::MAX as u64) as usize);
        page(value,limit,request.get("before").filter(|v| !v.is_null()),crate::serve::VIEW_BUDGET)
    });
    let value=match result {
        Ok(v)=>v,
        Err(error)=>json!({"outcome":if serde_json::from_slice::<Value>(body).ok().is_some_and(|v|v["action"]=="execute") {"unknown"} else {"rejected"},
            "message":format!("{error:#}")}),
    };
    (200,serde_json::to_vec(&value).unwrap_or_default())
}

#[cfg(test)] mod tests {
    use super::*;
    use std::collections::HashSet;
    #[test] fn saved_page_projection_keeps_exact_source_and_cursor() {
        let page=json!({"epoch":"e","before":7,"events":[
            {"seq":8,"type":"user_message","text":"question"},
            {"seq":9,"type":"tool_completed","name":"read","summary":"own file","output":"output"},
            {"seq":10,"type":"assistant_message","text":"answer"},
            {"seq":11,"type":"session","text":"not a message"}]});
        let value=project_history("remote/same",&page).unwrap();
        assert_eq!(value["target"],"remote/same");assert_eq!(value["before"],7);
        assert_eq!(value["rows"].as_array().unwrap().len(),3);
        assert_eq!(value["rows"][1]["text"],"read\nown file\noutput");
        assert!(project_history("a",&json!({})).is_err());
    }

    fn listing(n: u64) -> Value {
        let items: Vec<Value> = (0..n).map(|i| json!({"key": format!("m/s{i:05}"), "created": i / 2, "name": "归档".repeat(20)})).collect();
        json!({"outcome": "read", "items": items, "layoutAvailable": false})
    }

    #[test]
    fn pages_walk_every_archived_item_once_newest_first() {
        let mut seen = Vec::new();
        let mut cursor: Option<Value> = None;
        for _ in 0..100 {
            let out = page(listing(1_001), Some(64), cursor.as_ref(), crate::serve::VIEW_BUDGET).unwrap();
            let items = out["items"].as_array().unwrap();
            assert!(items.len() <= 64);
            seen.extend(items.iter().map(|i| (i["created"].as_u64().unwrap(), i["key"].as_str().unwrap().to_string())));
            if out["next"].is_null() {
                break;
            }
            cursor = Some(out["next"].clone());
        }
        assert_eq!(seen.len(), 1_001);
        let mut sorted = seen.clone();
        sorted.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
        assert_eq!(seen, sorted, "新到旧，同一时刻按 key");
        assert_eq!(seen.iter().map(|s| &s.1).collect::<HashSet<_>>().len(), 1_001, "不重不漏");
    }

    #[test]
    fn a_page_never_exceeds_the_budget() {
        let budget = 20_000;
        let out = page(listing(5_000), Some(10_000), None, budget).unwrap();
        assert!(serde_json::to_vec(&out).unwrap().len() <= budget);
        let n = out["items"].as_array().unwrap().len();
        assert!(n > 10 && n < 5_000);
        assert_eq!(out["next"]["key"], out["items"][n - 1]["key"]);
    }

    #[test]
    fn unpaged_requests_stay_unchanged_until_they_would_not_fit() {
        let small = listing(10);
        assert_eq!(page(small.clone(), None, None, crate::serve::VIEW_BUDGET).unwrap(), small);
        let big = page(listing(5_000), None, None, 20_000).unwrap();
        assert!(serde_json::to_vec(&big).unwrap().len() <= 20_000);
        assert!(big["next"].is_object());
        assert!(page(listing(3), None, Some(&json!({"key": "x"})), 1_000).is_err(), "游标缺 created 是请求错了");
    }
}
