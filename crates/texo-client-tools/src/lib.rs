//! L2 `modules/client-tools`: pure client-side Markdown live-preview engine and
//! cross-platform domain parsing rules shared by Mac (`TexoCore`) and Android,
//! intentionally excluded from headless Engine / CLI builds.
pub mod domain;
pub mod markdown;

use anyhow::Result;
use serde_json::Value;

pub fn dispatch(method: &str, input: &Value) -> Result<Option<Value>> {
    if let Some(value) = markdown::dispatch(method, input)? {
        return Ok(Some(value));
    }
    domain::dispatch(method, input)
}
