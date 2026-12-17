//! Wait for the configured model endpoint, not a third-party "internet" host.
//! Probes carry neither credentials nor conversation content and never infer.
use crate::provider::Provider;
use anyhow::Result;
use serde_json::json;
use std::time::Duration;
use tokio::time::Instant;

#[derive(Clone, Debug)]
pub(crate) struct Recovery {
    pub probe_timeout: Duration,
    pub initial_delay: Duration,
    pub max_delay: Duration,
}

#[cfg(test)]
mod tests;

impl Default for Recovery {
    fn default() -> Self {
        Self {
            probe_timeout: Duration::from_secs(5),
            initial_delay: Duration::from_secs(2),
            max_delay: Duration::from_secs(15),
        }
    }
}

impl Recovery {
    pub async fn reachable(&self, provider: &Provider) -> bool {
        // Reuse the provider's TLS/proxy configuration, but no authentication.
        // 401/404/405/5xx still prove that HTTP is reachable; their model request
        // errors remain subject to the ordinary finite retry policy.
        provider
            .client
            .head(&provider.base_url)
            .timeout(self.probe_timeout)
            .send()
            .await
            .is_ok()
    }

    /// Called only after a failed probe. Dropping the turn cancels sleep/request.
    pub async fn wait(&self, provider: &Provider, generation: &str, attempt: usize) -> Result<()> {
        crate::progress::network_wait()?;
        if let Some(trace) = &provider.trace {
            trace.record("network_wait_started", json!({"generation_id":generation,"attempt":attempt,
                "probe_timeout_ms":self.probe_timeout.as_millis(),"max_delay_ms":self.max_delay.as_millis()}))?;
        }
        let started = Instant::now();
        let mut delay = self.initial_delay;
        let mut probes = 1;
        loop {
            tokio::time::sleep(delay).await;
            probes += 1;
            if self.reachable(provider).await {
                if let Some(trace) = &provider.trace {
                    trace.record(
                        "network_restored",
                        json!({"generation_id":generation,"attempt":attempt,
                        "elapsed_ms":started.elapsed().as_millis(),"probes":probes}),
                    )?;
                }
                return Ok(());
            }
            delay = delay.saturating_mul(2).min(self.max_delay);
        }
    }
}
