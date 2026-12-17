//! Durable supervision belongs to the parent's Core. Child locations are routes
//! already configured on that machine, never credentials or copied SSH config.
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Child {
    pub session: crate::SessionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    Follow {
        parent: crate::SessionId,
        child: Child,
    },
    Status {
        parent: crate::SessionId,
    },
    /// A parent deliberately collecting results need not be woken about them.
    Acknowledge {
        parent: crate::SessionId,
        child: Child,
        sequence: u64,
        status: String,
    },
    Pause {
        parent: crate::SessionId,
    },
    /// Explicitly re-arm after cancellation/archive/budget exhaustion.
    Resume {
        parent: crate::SessionId,
        max_wakes: u32,
    },
}
