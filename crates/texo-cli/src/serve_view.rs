//!
//!
//!
//!
//!
//!
//!
//!
//!
//!

use std::cell::RefCell;
use std::collections::HashMap;

use anyhow::Result;
pub use texo_layout::session_rows::View;
use texo_layout::session_rows::{self, LayoutView, MachineSessions};
use texo_proto::broker::RuntimeSource;
use texo_proto::model::Session;

pub struct MachineList {
    pub machine: String,
    pub sessions: Vec<Session>,
    pub source: Option<RuntimeSource>,
}

fn layout_view() -> LayoutView {
    let root = texo_proto::paths::root();
    let state = crate::workspaces_store::load(&root).ok().flatten();
    let preferences=std::fs::read_to_string(root.join("view-state.json")).ok().and_then(|s|serde_json::from_str::<serde_json::Value>(&s).ok()).unwrap_or_default();
    state.map(|state|LayoutView::from_value(texo_layout::context::local_view(state,&preferences))).unwrap_or_default()
}

///
pub fn build(lists: Vec<MachineList>) -> Result<View> {
    let layout = layout_view();
    let icons = texo_proto::paths::root().join("favicons");
    let seen: RefCell<HashMap<String, bool>> = RefCell::default();
    let has_icon = |name: &str| -> bool {
        *seen
            .borrow_mut()
            .entry(name.to_string())
            .or_insert_with(|| icons.join(format!("{name}.png")).exists())
    };
    let inputs: Vec<MachineSessions<'_>> = lists
        .iter()
        .map(|list| MachineSessions {
            machine: &list.machine,
            sessions: list.sessions.iter().collect(),
            runtime_source: list.source.as_ref(),
            core_build: Some(texo_proto::BUILD_SHA),
            offline: false,
        })
        .collect();
    Ok(session_rows::build(&inputs, &layout, &has_icon))
}
