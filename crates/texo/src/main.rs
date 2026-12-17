//!

use std::ffi::OsStr;

fn main() -> anyhow::Result<()> {
    let argv1 = std::env::args_os().nth(1);
    match argv1.as_deref().and_then(OsStr::to_str) {
        Some("__session-host") => {
            texo_cli::set_unified_self(true);
            texo_session::run_session_host_subcommand()
        },
        Some("__engine" | "__broker" | "engine") => {
            // SAFETY: this process entry point has not started any threads.
            unsafe { std::env::remove_var(texo_proto::pane::PROCESS_SCOPE_ENV); }
            texo_broker::set_unified_self(true);
            texo_broker::run_broker()
        }
        _ => {
            texo_cli::set_unified_self(true);
            texo_cli::main()
        }
    }
}
