use dashmap::DashMap;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};

const LATENCY_WINDOW: usize = 256;
const CONSECUTIVE_FAILURE_THRESHOLD: u32 = 2;

#[derive(Debug, Default)]
struct ProviderState {
    requests: u64,
    hits: u64,
    misses: u64,
    errors_403: u64,
    errors_502: u64,
    timeouts: u64,
    other_errors: u64,
    consecutive_failures: u32,
    cooldown_until: Option<Instant>,
    latencies_ms: VecDeque<u64>,
}

#[derive(Debug, Default)]
struct HostBreakerState {
    consecutive_failures: u32,
    cooldown_until: Option<Instant>,
    errors_403: u64,
    errors_502: u64,
    other_errors: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ErrorCounts {
    pub http403: u64,
    pub http502: u64,
    pub timeouts: u64,
    pub other: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderHealthSnapshot {
    pub requests: u64,
    pub hits: u64,
    pub misses: u64,
    pub hit_rate: f64,
    pub p50_latency_ms: u64,
    pub p95_latency_ms: u64,
    pub error_counts: ErrorCounts,
    pub cooling: bool,
    pub cooldown_remaining_secs: u64,
}

/// Shared lock-free / fine-grained DashMap-backed telemetry and circuit breaker registry
/// for providers and upstream proxy hosts.
pub struct ProviderMetrics {
    providers: DashMap<String, Mutex<ProviderState>>,
    hosts: DashMap<String, Mutex<HostBreakerState>>,
    cooldown: Duration,
}

impl ProviderMetrics {
    pub fn new(cooldown_secs: u64) -> Self {
        Self {
            providers: DashMap::new(),
            hosts: DashMap::new(),
            cooldown: Duration::from_secs(cooldown_secs.max(1)),
        }
    }

    pub fn cooldown_duration(&self) -> Duration {
        self.cooldown
    }

    pub fn is_provider_cooling(&self, provider: &str) -> bool {
        let Some(entry) = self.providers.get(provider) else {
            return false;
        };
        let state = entry.value().lock().unwrap();
        matches!(state.cooldown_until, Some(until) if until > Instant::now())
    }

    pub fn is_host_cooling(&self, host: &str) -> bool {
        let key = host.to_ascii_lowercase();
        let Some(entry) = self.hosts.get(&key) else {
            return false;
        };
        let state = entry.value().lock().unwrap();
        matches!(state.cooldown_until, Some(until) if until > Instant::now())
    }

    /// Record a completed provider query. Consecutive HTTP 4xx/5xx errors or timeouts open
    /// the 60s circuit breaker. Auth/PoW/rate-limit gates (401/403/429) trip immediately so
    /// gated endpoints are not hammered.
    pub fn record_provider_outcome(
        &self,
        provider: &str,
        latency_ms: u64,
        stream_count: usize,
        http_status_err: Option<u16>,
        is_timeout: bool,
        is_other_err: bool,
    ) {
        let entry = self
            .providers
            .entry(provider.to_string())
            .or_insert_with(|| Mutex::new(ProviderState::default()));
        let mut st = entry.value().lock().unwrap();
        st.requests += 1;
        if st.latencies_ms.len() >= LATENCY_WINDOW {
            st.latencies_ms.pop_front();
        }
        st.latencies_ms.push_back(latency_ms);

        if stream_count > 0 {
            st.hits += 1;
            st.consecutive_failures = 0;
            st.cooldown_until = None;
            return;
        }

        st.misses += 1;
        if is_timeout {
            st.timeouts += 1;
            st.consecutive_failures = st.consecutive_failures.saturating_add(1);
            if st.consecutive_failures >= CONSECUTIVE_FAILURE_THRESHOLD {
                st.cooldown_until = Some(Instant::now() + self.cooldown);
            }
        } else if let Some(code) = http_status_err {
            match code {
                403 => st.errors_403 += 1,
                502 => st.errors_502 += 1,
                _ => st.other_errors += 1,
            }
            if (400..600).contains(&code) && code != 404 {
                st.consecutive_failures = st.consecutive_failures.saturating_add(1);
                if matches!(code, 401 | 403 | 429)
                    || st.consecutive_failures >= CONSECUTIVE_FAILURE_THRESHOLD
                {
                    st.cooldown_until = Some(Instant::now() + self.cooldown);
                }
            }
        } else if is_other_err {
            st.other_errors += 1;
            st.consecutive_failures = st.consecutive_failures.saturating_add(1);
            if st.consecutive_failures >= CONSECUTIVE_FAILURE_THRESHOLD {
                st.cooldown_until = Some(Instant::now() + self.cooldown);
            }
        } else {
            // Clean empty catalog miss (e.g. title not stocked) does not trip breaker.
            st.consecutive_failures = 0;
        }
    }

    pub fn record_host_success(&self, host: &str) {
        let key = host.to_ascii_lowercase();
        if let Some(entry) = self.hosts.get(&key) {
            let mut st = entry.value().lock().unwrap();
            st.consecutive_failures = 0;
            st.cooldown_until = None;
        }
    }

    pub fn record_proxy_status(&self, host: &str, status: u16) {
        let key = host.to_ascii_lowercase();
        let entry = self
            .hosts
            .entry(key)
            .or_insert_with(|| Mutex::new(HostBreakerState::default()));
        let mut st = entry.value().lock().unwrap();
        if (200..400).contains(&status) {
            st.consecutive_failures = 0;
            st.cooldown_until = None;
            return;
        }
        match status {
            403 => st.errors_403 += 1,
            502 => st.errors_502 += 1,
            _ => st.other_errors += 1,
        }
        if (400..600).contains(&status) {
            st.consecutive_failures = st.consecutive_failures.saturating_add(1);
            if st.consecutive_failures >= CONSECUTIVE_FAILURE_THRESHOLD {
                st.cooldown_until = Some(Instant::now() + self.cooldown);
            }
        }
    }

    pub fn snapshot_providers(&self) -> serde_json::Map<String, serde_json::Value> {
        let now = Instant::now();
        let mut out = serde_json::Map::new();
        for item in self.providers.iter() {
            let st = item.value().lock().unwrap();
            let hit_rate = if st.requests > 0 {
                ((st.hits as f64 / st.requests as f64) * 10_000.0).round() / 10_000.0
            } else {
                0.0
            };
            let (p50, p95) = compute_percentiles(&st.latencies_ms);
            let (cooling, remaining) = match st.cooldown_until {
                Some(until) if until > now => (true, until.duration_since(now).as_secs()),
                _ => (false, 0),
            };
            let snap = ProviderHealthSnapshot {
                requests: st.requests,
                hits: st.hits,
                misses: st.misses,
                hit_rate,
                p50_latency_ms: p50,
                p95_latency_ms: p95,
                error_counts: ErrorCounts {
                    http403: st.errors_403,
                    http502: st.errors_502,
                    timeouts: st.timeouts,
                    other: st.other_errors,
                },
                cooling,
                cooldown_remaining_secs: remaining,
            };
            out.insert(item.key().clone(), serde_json::to_value(snap).unwrap_or_default());
        }
        out
    }

    pub fn snapshot_proxy_hosts(&self) -> serde_json::Map<String, serde_json::Value> {
        let now = Instant::now();
        let mut out = serde_json::Map::new();
        for item in self.hosts.iter() {
            let st = item.value().lock().unwrap();
            let (cooling, remaining) = match st.cooldown_until {
                Some(until) if until > now => (true, until.duration_since(now).as_secs()),
                _ => (false, 0),
            };
            out.insert(
                item.key().clone(),
                serde_json::json!({
                    "http403": st.errors_403,
                    "http502": st.errors_502,
                    "other": st.other_errors,
                    "cooling": cooling,
                    "cooldownRemainingSecs": remaining,
                }),
            );
        }
        out
    }
}

fn compute_percentiles(samples: &VecDeque<u64>) -> (u64, u64) {
    if samples.is_empty() {
        return (0, 0);
    }
    let mut sorted: Vec<u64> = samples.iter().copied().collect();
    sorted.sort_unstable();
    let n = sorted.len();
    let p50 = sorted[((n - 1) * 50) / 100];
    let p95 = sorted[((n - 1) * 95) / 100];
    (p50, p95)
}

/// Best-effort extraction of an HTTP status code or timeout flag from an `anyhow::Error`.
pub fn classify_error(err: &anyhow::Error) -> (Option<u16>, bool) {
    let msg = format!("{err:#}");
    let lower = msg.to_ascii_lowercase();
    let is_timeout = lower.contains("timed out") || lower.contains("timeout");
    for needle in ["http ", "status ", "status code "] {
        if let Some(pos) = lower.find(needle) {
            let rest = &lower[pos + needle.len()..];
            let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
            if let Ok(code) = digits.parse::<u16>() {
                if (100..600).contains(&code) {
                    return (Some(code), is_timeout);
                }
            }
        }
    }
    if lower.contains("403 forbidden") || lower.contains("forbidden") {
        return (Some(403), is_timeout);
    }
    if lower.contains("401 unauthorized") || lower.contains("cap pass") {
        return (Some(401), is_timeout);
    }
    if lower.contains("429 too many") || lower.contains("rate limit") {
        return (Some(429), is_timeout);
    }
    if lower.contains("502 bad gateway") {
        return (Some(502), is_timeout);
    }
    (None, is_timeout)
}
