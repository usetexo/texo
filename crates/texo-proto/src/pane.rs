//! Private control plane for a Claude PTY. Terminal bytes use the existing attach protocol.
use serde::{Deserialize, Serialize};

pub const PROCESS_SCOPE_ENV: &str = "TEXO_PANE_SCOPE";

#[derive(Serialize, Deserialize)]
pub enum Request {
    State,
    Capture {
        styled: bool,
        history: bool,
    },
    Input {
        text: String,
        expected_pid: Option<u32>,
    },
    Stop,
}

#[derive(Default, Serialize, Deserialize)]
pub struct Reply {
    pub pid: u32,
    pub dead: bool,
    pub cwd: String,
    pub screen: String,
    pub cursor: (u16, u16),
    pub error: Option<String>,
}
