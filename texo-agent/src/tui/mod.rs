mod composer;
mod decisions;
mod diagnostics;
mod driver;
mod history;
mod host;
mod input;
mod pool;
mod prompts;
mod settings;
mod tasks;
mod tools;
mod transcript;
mod usage;
mod viewport;

use anyhow::Result;
use serde_json::Value;

// Panels project observations without invoking backend actions. Only explicit
// keyboard actions may return a command to the driver.
enum Action {
    Show(String),
    Send(Value),
    Credential(Value),
    Insert(String),
}
trait Panel {
    fn focus(&self) -> Option<&str> {
        None
    }
    fn event(&mut self, event: &Value) -> Option<String>;
    fn action(&mut self, line: &str) -> Result<Option<Action>>;
}
// Add a panel here to receive replay and live observations, route commands and
// claim an editor focus by stable request ID. The driver owns the only writer.
fn panels() -> Vec<Box<dyn Panel>> {
    vec![Box::new(decisions::Decisions::default())]
}

pub use driver::run;
