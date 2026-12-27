//! Measured endpoint RTT cache used to seed QUIC `initial_rtt`.
//!
//! quiche starts loss detection and pacing from a fixed 333 ms initial
//! RTT. On the low-latency endpoints this client deliberately selects
//! (tens of milliseconds), that makes the first probe timeout and the
//! early pacing rate far too conservative, and on a genuinely slow path
//! it fires spurious probe timeouts. When a previous connection or an
//! authenticated handshake probe to the *same* endpoint already measured
//! a smoothed RTT on the *same* physical-network generation, seeding the
//! next connection with that measurement is strictly better evidence
//! than the constant. Nothing is seeded without a real measurement:
//! a first-ever connection to an endpoint keeps quiche's default.
//!
//! Samples expire quickly and are generation-scoped, so a network change
//! (Wi-Fi to cellular, a new physical interface) cannot resurrect a
//! stale low RTT on a path where it no longer holds. The cache is
//! process-local only; it is never persisted or reported.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// Oldest sample still trusted as a seed. Endpoint selection and
/// reconnects normally happen seconds after a probe or a lane death;
/// ten minutes bounds how stale a same-generation sample can get.
const SAMPLE_TTL: Duration = Duration::from_secs(600);
/// Hard bound on remembered endpoints; the oldest sample is evicted.
const MAX_ENDPOINTS: usize = 64;
/// Floor for a seed. A sub-5 ms smoothed RTT to a MASQUE endpoint is
/// either loopback (tests) or a measurement artifact, and seeding it
/// would make the first probe timeout fire before a real WAN path can
/// answer.
const MIN_SEED_RTT: Duration = Duration::from_millis(5);
/// Ceiling for a seed. A measured RTT above this still seeds at the
/// ceiling: it is closer to the truth than the 333 ms default, while
/// an unbounded sample (a path that was collapsing when measured)
/// cannot park loss detection for seconds.
const MAX_SEED_RTT: Duration = Duration::from_millis(1_000);

#[derive(Clone, Copy)]
struct Sample {
    rtt: Duration,
    generation: Option<u64>,
    recorded_at: Instant,
}

#[derive(Default)]
struct EndpointRttCache {
    samples: HashMap<SocketAddr, Sample>,
}

impl EndpointRttCache {
    fn record(
        &mut self,
        endpoint: SocketAddr,
        measured_rtt: Duration,
        generation: Option<u64>,
        now: Instant,
    ) {
        if measured_rtt.is_zero() {
            return;
        }
        // Smooth against a fresh same-generation sample so one
        // congested second (or one lucky handshake) does not become
        // the seed; a generation change replaces outright because the
        // old path no longer exists.
        let rtt = match self.samples.get(&endpoint) {
            Some(previous)
                if previous.generation == generation
                    && now.saturating_duration_since(previous.recorded_at) <= SAMPLE_TTL =>
            {
                previous.rtt * 3 / 4 + measured_rtt / 4
            }
            _ => measured_rtt,
        };
        if !self.samples.contains_key(&endpoint)
            && self.samples.len() >= MAX_ENDPOINTS
            && let Some(oldest) = self
                .samples
                .iter()
                .min_by_key(|(_, sample)| sample.recorded_at)
                .map(|(endpoint, _)| *endpoint)
        {
            self.samples.remove(&oldest);
        }
        self.samples.insert(
            endpoint,
            Sample {
                rtt,
                generation,
                recorded_at: now,
            },
        );
    }

    fn seed(
        &self,
        endpoint: SocketAddr,
        generation: Option<u64>,
        now: Instant,
    ) -> Option<Duration> {
        let sample = self.samples.get(&endpoint)?;
        if now.saturating_duration_since(sample.recorded_at) > SAMPLE_TTL {
            return None;
        }
        // A sample measured on a known generation only seeds that
        // generation. Unknown-generation samples (callers without a
        // protector generation) and unknown-generation connects fall
        // back to the TTL alone.
        if let (Some(measured), Some(current)) = (sample.generation, generation)
            && measured != current
        {
            return None;
        }
        Some(sample.rtt.clamp(MIN_SEED_RTT, MAX_SEED_RTT))
    }
}

fn cache() -> &'static Mutex<EndpointRttCache> {
    static CACHE: OnceLock<Mutex<EndpointRttCache>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(EndpointRttCache::default()))
}

/// Records a smoothed RTT measured on an established connection or an
/// authenticated handshake probe to `endpoint`. Callers must only pass
/// values backed by a real RTT sample (quiche `min_rtt` present), never
/// the configured initial RTT.
pub(crate) fn record_measured_rtt(
    endpoint: SocketAddr,
    measured_rtt: Duration,
    generation: Option<u64>,
) {
    if let Ok(mut cache) = cache().lock() {
        cache.record(endpoint, measured_rtt, generation, Instant::now());
    }
}

/// The measured seed for a new connection to `endpoint`, or `None` to
/// keep quiche's default initial RTT.
pub(crate) fn seeded_initial_rtt(
    endpoint: SocketAddr,
    generation: Option<u64>,
) -> Option<Duration> {
    cache()
        .lock()
        .ok()
        .and_then(|cache| cache.seed(endpoint, generation, Instant::now()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn endpoint(port: u16) -> SocketAddr {
        SocketAddr::from(([162, 159, 198, 1], port))
    }

    #[test]
    fn no_measurement_no_seed() {
        let cache = EndpointRttCache::default();
        assert_eq!(cache.seed(endpoint(443), Some(1), Instant::now()), None);
    }

    #[test]
    fn measured_rtt_seeds_same_endpoint_and_generation_only() {
        let mut cache = EndpointRttCache::default();
        let now = Instant::now();
        cache.record(endpoint(443), Duration::from_millis(42), Some(7), now);
        assert_eq!(
            cache.seed(endpoint(443), Some(7), now),
            Some(Duration::from_millis(42))
        );
        // Different port is a different endpoint; a new physical
        // generation must not inherit the old path's RTT.
        assert_eq!(cache.seed(endpoint(8443), Some(7), now), None);
        assert_eq!(cache.seed(endpoint(443), Some(8), now), None);
    }

    #[test]
    fn seed_expires_and_is_clamped() {
        let mut cache = EndpointRttCache::default();
        let now = Instant::now();
        cache.record(endpoint(443), Duration::from_millis(2), Some(1), now);
        assert_eq!(cache.seed(endpoint(443), Some(1), now), Some(MIN_SEED_RTT));
        cache.record(endpoint(8443), Duration::from_secs(5), Some(1), now);
        assert_eq!(cache.seed(endpoint(8443), Some(1), now), Some(MAX_SEED_RTT));
        assert_eq!(
            cache.seed(
                endpoint(443),
                Some(1),
                now + SAMPLE_TTL + Duration::from_secs(1)
            ),
            None
        );
    }

    #[test]
    fn repeated_samples_smooth_and_generation_change_replaces() {
        let mut cache = EndpointRttCache::default();
        let now = Instant::now();
        cache.record(endpoint(443), Duration::from_millis(40), Some(1), now);
        cache.record(endpoint(443), Duration::from_millis(80), Some(1), now);
        assert_eq!(
            cache.seed(endpoint(443), Some(1), now),
            Some(Duration::from_millis(50))
        );
        cache.record(endpoint(443), Duration::from_millis(200), Some(2), now);
        assert_eq!(
            cache.seed(endpoint(443), Some(2), now),
            Some(Duration::from_millis(200))
        );
    }

    #[test]
    fn cache_is_bounded() {
        let mut cache = EndpointRttCache::default();
        let now = Instant::now();
        for port in 0..(MAX_ENDPOINTS as u16 + 8) {
            cache.record(
                endpoint(port),
                Duration::from_millis(30),
                Some(1),
                now + Duration::from_millis(u64::from(port)),
            );
        }
        assert_eq!(cache.samples.len(), MAX_ENDPOINTS);
        assert_eq!(cache.seed(endpoint(0), Some(1), now), None);
    }
}
