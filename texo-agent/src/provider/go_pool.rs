use super::*;
use crate::config::{Config, GoAccount};
use sha2::{Digest, Sha256};
use std::sync::{Arc, Mutex};
use std::time::Instant;

type Cooldown = Arc<Mutex<Option<(Instant, Option<u16>)>>>;

#[derive(Default)]
struct RouteHistory {
    last: Arc<Mutex<Option<String>>>,
    cooldowns: std::collections::HashMap<String, Cooldown>,
}

/// Owned by one runtime. Keep observations across reload and route switches,
/// without retaining credentials from a discarded provider.
#[derive(Default)]
pub(crate) struct PoolHistory(
    std::collections::HashMap<(String, Option<String>, Option<String>), RouteHistory>,
);

#[derive(Clone)]
struct Member {
    account: GoAccount,
    alias: String,
    key: Option<String>,
    helper: Option<String>,
    bearer_auth: bool,
    cooldown: Cooldown,
}

impl Member {
    fn eligible(&self) -> bool {
        self.account.enabled
            && (self.key.as_ref().is_some_and(|k| !k.trim().is_empty()) || self.helper.is_some())
    }
    fn available(&self, now: Instant) -> bool {
        self.cooldown
            .lock()
            .unwrap()
            .is_none_or(|(until, _)| now >= until)
    }
}

#[derive(Clone)]
pub(super) struct Pool {
    base: String,
    members: Vec<Member>,
    fixed: bool,
    last: Arc<Mutex<Option<String>>>,
}

impl Provider {
    pub(crate) fn profile_alias(id: &str) -> String {
        format!(
            "套餐#{}",
            &format!("{:x}", Sha256::digest(id.as_bytes()))[..16]
        )
    }
    pub(crate) fn pool_snapshot(&self) -> Value {
        let Some(pool) = &self.pool else {
            return json!({"members":[]});
        };
        let now = Instant::now();
        let members: Vec<_> = pool.members.iter().map(|m| {
            let cooldown = *m.cooldown.lock().unwrap();
            let seconds = cooldown.map_or(0, |(deadline, _)| {
                let left = deadline.saturating_duration_since(now);
                left.as_secs() + u64::from(left.subsec_nanos() != 0)
            });
            let eligible = m.eligible();
            json!({"alias":m.alias,"enabled":m.account.enabled,"available":eligible && seconds == 0,
                "cooldown_seconds":seconds,"limit_status":cooldown.and_then(|(_,status)|status)})
        }).collect();
        json!({"members":members,"fixed":self.account.as_ref().filter(|_|pool.fixed).map(|a|Self::profile_alias(&a.profile_id)),
            "last_attempted":*pool.last.lock().unwrap()})
    }
    pub(crate) fn attach_pool_history(&mut self, history: &mut PoolHistory) {
        if let (Some(pool), Some(account)) = (&mut self.pool, &self.account) {
            let standalone = account.pool.is_none().then(|| account.profile_id.clone());
            let route = history
                .0
                .entry((self.base_url.clone(), account.pool.clone(), standalone))
                .or_default();
            let pool = Arc::make_mut(pool);
            pool.last = route.last.clone();
            for member in &mut pool.members {
                member.cooldown = route
                    .cooldowns
                    .entry(member.account.profile_id.clone())
                    .or_default()
                    .clone();
            }
        }
        if let Some(reviewer) = &mut self.review_provider {
            reviewer.attach_pool_history(history);
        }
    }
}

impl Provider {
    pub(crate) fn inherit_account(&mut self, source: &Provider) {
        if self.kind == source.kind && self.base_url == source.base_url {
            self.account = source.account.clone();
            self.pool = source.pool.clone();
        }
    }

    pub(crate) fn configure_account(&mut self, config: &Config) {
        self.pool = None;
        self.account = None;
        if self.kind != ProviderKind::OpencodeGo
            || config.provider != self.kind
            || config
                .base_url
                .as_deref()
                .unwrap_or(crate::settings::default_url(self.kind))
                .trim_end_matches('/')
                != self.base_url
        {
            return;
        }
        self.account = config.account.clone();
        let Some(active) = &self.account else { return };

        let member = |account: &GoAccount, key, helper, bearer_auth| Member {
            account: account.clone(),
            alias: Self::profile_alias(&account.profile_id),
            key,
            helper,
            bearer_auth,
            cooldown: Default::default(),
        };
        let mut members = vec![member(
            active,
            Some(self.key.clone()),
            self.key_command.clone(),
            self.bearer_auth,
        )];
        for p in &config.provider_profiles {
            let Some(a) = &p.account else { continue };
            if p.provider == self.kind
                && p.base_url
                    .as_deref()
                    .unwrap_or(crate::settings::default_url(self.kind))
                    .trim_end_matches('/')
                    == self.base_url
                && a.profile_id != active.profile_id
                && active.pool.is_some()
                && a.pool == active.pool
            {
                members.push(member(
                    a,
                    p.api_key.clone(),
                    p.api_key_command.clone(),
                    p.bearer_auth,
                ));
            }
        }
        members.sort_by(|a, b| {
            (a.account.priority, &a.account.profile_id)
                .cmp(&(b.account.priority, &b.account.profile_id))
        });
        self.pool = Some(Arc::new(Pool {
            base: self.base_url.clone(),
            members,
            fixed: config.pinned,
            last: Default::default(),
        }));
    }

    pub(super) async fn respond_once(
        &self,
        messages: &[Message],
        definitions: &[Value],
        mut delta: impl FnMut(&str) -> Result<()>,
    ) -> Result<Response> {
        let Some(pool) = self
            .pool
            .as_ref()
            .filter(|p| self.kind == ProviderKind::OpencodeGo && p.base == self.base_url)
        else {
            if self.account.as_ref().is_some_and(|a| !a.enabled) {
                bail!("所选 Go 套餐已停用");
            }
            return Box::pin(self.respond_account(messages, definitions, delta)).await;
        };
        for member in &pool.members {
            if pool.fixed
                && self
                    .account
                    .as_ref()
                    .is_none_or(|a| a.profile_id != member.account.profile_id)
            {
                continue;
            }
            if !member.eligible() || !member.available(Instant::now()) {
                continue;
            }
            let mut attempt = self.clone();
            if self
                .account
                .as_ref()
                .is_none_or(|a| a.profile_id != member.account.profile_id)
            {
                attempt.account = Some(member.account.clone());
                attempt.key = member.key.clone().unwrap_or_default();
                attempt.key_command = member.helper.clone();
                attempt.bearer_auth = member.bearer_auth;
            }
            *pool.last.lock().unwrap() = Some(member.alias.clone());
            let mut visible = false;
            let result = Box::pin(attempt.respond_account(messages, definitions, |s| {
                visible |= !s.is_empty();
                delta(s)
            }))
            .await;
            match &result {
                Err(e) if e.downcast_ref::<RequestFailure>().is_some_and(|f| f.rotate) => {
                    let status = e.downcast_ref::<RequestFailure>().and_then(|f| f.status);
                    *member.cooldown.lock().unwrap() =
                        Some((Instant::now() + Duration::from_secs(60), status));
                    if visible || pool.fixed || member.account.pool.is_none() {
                        return result;
                    }
                }
                _ => return result,
            }
        }
        let aliases: Vec<_> = pool
            .members
            .iter()
            .filter(|m| {
                !pool.fixed
                    || self
                        .account
                        .as_ref()
                        .is_some_and(|a| a.profile_id == m.account.profile_id)
            })
            .map(|m| m.alias.as_str())
            .collect();
        bail!(
            "Go 号池暂无可用套餐（{}），请在冷却结束后重试或检查套餐额度。",
            aliases.join("、")
        )
    }
}

pub(super) fn limited_http(status: u16, body: &[u8]) -> bool {
    if !matches!(status, 400 | 402 | 403 | 429 | 503) {
        return false;
    }
    let value = serde_json::from_slice::<Value>(body).unwrap_or(Value::Null);
    let error = value.get("error").unwrap_or(&value);
    if ["code", "type"].iter().any(|field| {
        matches!(
            error[*field].as_str(),
            Some(
                "content_filter"
                    | "content_policy_violation"
                    | "safety_violation"
                    | "cancelled"
                    | "canceled"
            )
        )
    }) {
        return false;
    }
    status == 429 || limited(error)
}

pub(super) fn limited(error: &Value) -> bool {
    terminal_quota(error)
        || ["type", "code"].iter().any(|field| {
            matches!(
                error[*field].as_str(),
                Some(
                    "rate_limit_exceeded"
                        | "rate_limit_error"
                        | "quota_exceeded"
                        | "rate_limit"
                        | "quota_exhausted"
                        | "insufficient_credits"
                        | "subscription_quota_exceeded"
                        | "insufficient_balance"
                        | "RateLimitError"
                        | "QuotaExceededError"
                        | "UsageLimitError"
                        | "SubscriptionUsageLimitError"
                )
            )
        })
        || (error["code"].is_null()
            && error["type"].is_null()
            && error["message"].as_str().is_some_and(|s| {
                matches!(
                    s.trim().to_ascii_lowercase().as_str(),
                    "quota exceeded"
                        | "rate limit exceeded"
                        | "rate limit"
                        | "insufficient balance"
                        | "subscription quota exceeded"
                )
            }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_enabled_members_of_the_same_go_route_and_pool_are_used() {
        use crate::config::ProviderProfile;
        let base = "http://localhost:10/v1";
        let active: GoAccount =
            serde_json::from_value(json!({"profile_id":"primary","priority":20,"pool":"team"}))
                .unwrap();
        let mut config = Config {
            provider: ProviderKind::OpencodeGo,
            base_url: Some(base.into()),
            account: Some(active.clone()),
            ..Default::default()
        };
        for (id, url, enabled, pool, kind) in [
            ("backup", base, true, "team", ProviderKind::OpencodeGo),
            ("off", base, false, "team", ProviderKind::OpencodeGo),
            ("zen", base, true, "team", ProviderKind::OpencodeZen),
            ("other_pool", base, true, "other", ProviderKind::OpencodeGo),
            (
                "other_host",
                "http://localhost:11/v1",
                true,
                "team",
                ProviderKind::OpencodeGo,
            ),
        ] {
            let account = GoAccount {
                profile_id: id.into(),
                priority: 1,
                enabled,
                pool: Some(pool.into()),
                ..active.clone()
            };
            config.provider_profiles.push(ProviderProfile {
                provider: kind,
                account: Some(account),
                base_url: Some(url.into()),
                api_key: Some("fixture".into()),
                ..Default::default()
            });
        }
        let mut p = Provider::new("fixture".into(), base.into(), "kimi-k2.6".into()).unwrap();
        p.kind = config.provider;
        p.configure_account(&config);
        let members = &p.pool.as_ref().unwrap().members;
        assert_eq!(
            members
                .iter()
                .filter(|m| m.account.enabled)
                .map(|m| m.account.profile_id.as_str())
                .collect::<Vec<_>>(),
            ["backup", "primary"]
        );
    }

    #[test]
    fn reloading_a_pool_retains_cooldown_without_sharing_it_with_another_route() {
        let mut history = PoolHistory::default();
        let mut route = |base: &str, group: &str| {
            let config: Config =
                serde_json::from_value(json!({"provider":"opencode-go","base_url":base,
                "account":{"profile_id":"primary","pool":group}}))
                .unwrap();
            let mut provider =
                Provider::new("fixture".into(), base.into(), "kimi-k2.6".into()).unwrap();
            provider.kind = config.provider;
            provider.configure_account(&config);
            provider.attach_pool_history(&mut history);
            provider
        };
        let base = "http://localhost:10/v1";
        let initial = route(base, "team");
        let member = &initial.pool.as_ref().unwrap().members[0];
        *member.cooldown.lock().unwrap() =
            Some((Instant::now() + Duration::from_secs(60), Some(429)));
        assert_eq!(
            route(base, "other").pool_snapshot()["members"][0]["available"],
            true
        );
        assert_eq!(
            route("http://localhost:11/v1", "team").pool_snapshot()["members"][0]["available"],
            true
        );
        let restored = route(base, "team").pool_snapshot();
        assert_eq!(restored["members"][0]["available"], false);
        assert_eq!(restored["members"][0]["limit_status"], 429);
    }

    #[test]
    fn stream_errors_rotate_only_for_recognized_limits_and_hide_upstream_text() {
        assert!(!limited_http(
            429,
            br#"{"error":{"code":"content_policy_violation"}}"#
        ));
        for (code, rotate) in [
            ("rate_limit_error", true),
            ("quota_exceeded", true),
            ("content_policy_violation", false),
            ("cancelled", false),
        ] {
            let err = stream_error("Go", &json!({"code":code, "message":"fixture-private"}));
            assert_eq!(err.downcast_ref::<RequestFailure>().unwrap().rotate, rotate);
            assert!(!err.to_string().contains("fixture-private"));
        }
    }

    #[test]
    fn cooldown_recovers_at_deadline() {
        let deadline = Instant::now() + Duration::from_secs(60);
        let member = Member {
            account: serde_json::from_value(json!({"profile_id":"primary"})).unwrap(),
            key: None,
            helper: None,
            bearer_auth: false,
            alias: "test".into(),
            cooldown: Arc::new(Mutex::new(Some((deadline, Some(429))))),
        };
        assert!(!member.available(deadline - Duration::from_millis(1)));
        assert!(member.available(deadline));
    }
}
