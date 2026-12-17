use super::*;
use clap::ValueEnum;

#[derive(Clone, Copy, Debug, ValueEnum)]
pub enum Kind {
    Release,
    Device,
    #[value(name = "browser_profile")]
    BrowserProfile,
    Custom,
}
impl Kind {
    fn name(self) -> &'static str {
        match self {
            Self::Release => "release",
            Self::Device => "device",
            Self::BrowserProfile => "browser_profile",
            Self::Custom => "custom",
        }
    }
}
#[derive(Args)]
pub struct Resource {
    #[arg(long, value_enum)]
    kind: Kind,
    #[arg(long)]
    id: String,
}
#[derive(Subcommand)]
pub enum Lock {
    Acquire {
        #[command(flatten)]
        resource: Resource,
        #[arg(long, default_value_t=180, value_parser=clap::value_parser!(u64).range(15..=600))]
        ttl: u64,
        #[arg(long)]
        reason: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Renew {
        #[command(flatten)]
        resource: Resource,
        #[arg(long, value_parser=clap::value_parser!(i64).range(1..))]
        fence: i64,
        #[arg(long, default_value_t=180, value_parser=clap::value_parser!(u64).range(15..=600))]
        ttl: u64,
        #[arg(long)]
        json: bool,
    },
    Release {
        #[command(flatten)]
        resource: Resource,
        #[arg(long, value_parser=clap::value_parser!(i64).range(1..))]
        fence: i64,
        #[arg(long)]
        json: bool,
    },
    Ls {
        #[arg(long)]
        all: bool,
        #[arg(long)]
        json: bool,
    },
}
impl Lock {
    pub(super) fn intent(self) -> (&'static str, Value, bool) {
        match self {
            Self::Acquire {
                resource,
                ttl,
                reason,
                json,
            } => (
                "resource_lock.acquire",
                json!({"kind":resource.kind.name(),"resource_id":resource.id,"ttl_secs":ttl,"reason":reason}),
                json,
            ),
            Self::Renew {
                resource,
                fence,
                ttl,
                json,
            } => (
                "resource_lock.renew",
                json!({"kind":resource.kind.name(),"resource_id":resource.id,"fencing_token":fence,"ttl_secs":ttl}),
                json,
            ),
            Self::Release {
                resource,
                fence,
                json,
            } => (
                "resource_lock.release",
                json!({"kind":resource.kind.name(),"resource_id":resource.id,"fencing_token":fence}),
                json,
            ),
            Self::Ls { all, json } => ("resource_lock.list", json!({"all":all}), json),
        }
    }
}
