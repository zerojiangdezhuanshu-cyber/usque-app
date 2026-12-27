//! Bounded candidate racing inside the selected tunnel or final chained exit.
use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::hash::Hash;
use std::sync::Mutex;
use std::time::Duration;
use tokio::time::{Instant, sleep_until, timeout_at};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum Transport {
    Udp,
    Tcp,
}

/// Per-server health used only to order hedged candidates. A cooling-down
/// server is tried later, never excluded: every configured server remains
/// reachable within the shared deadline, so a stale health record (for
/// example after a network change the owner did not scope) can cost
/// ordering, not resolution. Owners call [`Self::sync_scope`] when the
/// network generation changes to drop records from the previous network.
pub(crate) struct DnsServerHealth<S> {
    inner: Mutex<HealthInner<S>>,
}

struct HealthInner<S> {
    scope: Option<u64>,
    entries: HashMap<S, HealthEntry>,
}

#[derive(Clone, Copy)]
struct HealthEntry {
    ewma: Option<Duration>,
    failures: u32,
    cooldown_until: Option<Instant>,
    last_seen: Instant,
}

const MAX_HEALTH_ENTRIES: usize = 256;
const UNKNOWN_SERVER_SCORE: Duration = Duration::from_millis(200);
const FAILURE_PENALTY: Duration = Duration::from_millis(250);

impl<S: Copy + Eq + Hash> Default for DnsServerHealth<S> {
    fn default() -> Self {
        Self::new()
    }
}

impl<S: Copy + Eq + Hash> DnsServerHealth<S> {
    pub(crate) fn new() -> Self {
        Self {
            inner: Mutex::new(HealthInner {
                scope: None,
                entries: HashMap::new(),
            }),
        }
    }

    /// Drop all records when the owner's network scope changes.
    pub(crate) fn sync_scope(&self, scope: u64) {
        let mut inner = self.lock();
        if inner.scope != Some(scope) {
            inner.scope = Some(scope);
            inner.entries.clear();
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HealthInner<S>> {
        self.inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Stable ordering: healthy servers by observed latency plus failure
    /// penalty, then cooling-down servers by earliest cooldown expiry.
    /// Configured order breaks ties.
    pub(crate) fn order(&self, servers: &[S]) -> Vec<S> {
        let now = Instant::now();
        let inner = self.lock();
        let mut ranked: Vec<(usize, S)> = servers.iter().copied().enumerate().collect();
        ranked.sort_by(|(left_index, left), (right_index, right)| {
            let key = |server: &S| {
                let entry = inner.entries.get(server);
                let cooling = entry
                    .and_then(|entry| entry.cooldown_until)
                    .filter(|until| *until > now);
                let score = entry
                    .and_then(|entry| entry.ewma)
                    .unwrap_or(UNKNOWN_SERVER_SCORE)
                    + FAILURE_PENALTY * entry.map_or(0, |entry| entry.failures.min(8));
                (cooling.is_some(), cooling, score)
            };
            key(left).cmp(&key(right)).then(left_index.cmp(right_index))
        });
        ranked.into_iter().map(|(_, server)| server).collect()
    }

    fn entry(&self, server: S) -> std::sync::MutexGuard<'_, HealthInner<S>> {
        let mut inner = self.lock();
        let now = Instant::now();
        if inner.entries.len() >= MAX_HEALTH_ENTRIES && !inner.entries.contains_key(&server) {
            inner
                .entries
                .retain(|_, entry| now.duration_since(entry.last_seen) < Duration::from_secs(600));
            while inner.entries.len() >= MAX_HEALTH_ENTRIES {
                let Some(oldest) = inner
                    .entries
                    .iter()
                    .min_by_key(|(_, entry)| entry.last_seen)
                    .map(|(server, _)| *server)
                else {
                    break;
                };
                inner.entries.remove(&oldest);
            }
        }
        inner.entries.entry(server).or_insert(HealthEntry {
            ewma: None,
            failures: 0,
            cooldown_until: None,
            last_seen: now,
        });
        inner
    }

    pub(crate) fn record_success(&self, server: S, elapsed: Duration) {
        let mut inner = self.entry(server);
        let entry = inner.entries.get_mut(&server).expect("entry inserted");
        let sample = elapsed.min(Duration::from_secs(4));
        entry.ewma = Some(match entry.ewma {
            Some(previous) => previous * 3 / 4 + sample / 4,
            None => sample,
        });
        entry.failures = 0;
        entry.cooldown_until = None;
        entry.last_seen = Instant::now();
    }

    pub(crate) fn record_failure(&self, server: S) {
        let mut inner = self.entry(server);
        let entry = inner.entries.get_mut(&server).expect("entry inserted");
        entry.failures = entry.failures.saturating_add(1);
        entry.last_seen = Instant::now();
        if entry.failures >= 2 {
            // 5s, 10s, 20s, 40s, then capped at 60s. Ordering only: a
            // cooling server is still tried if healthier ones fail.
            let shift = (entry.failures - 2).min(4);
            let cooldown = Duration::from_secs((5u64 << shift).min(60));
            entry.cooldown_until = Some(entry.last_seen + cooldown);
        }
    }
}

/// All servers and protocols share the same two active slots and deadline.
/// Preserve the 250 ms backup-server start. A single resolver gets a TCP
/// hedge after 250 ms; with two UDP requests active, TCP waits for capacity.
pub(crate) async fn query_auto<S: Copy + Eq + Hash, T, F, Fut>(
    servers: &[S],
    deadline: Instant,
    health: Option<&DnsServerHealth<(S, Transport)>>,
    mut attempt: F,
) -> Result<T, String>
where
    F: FnMut(S, Transport, Instant) -> Fut,
    Fut: Future<Output = Result<T, String>>,
{
    let mut candidates = Vec::with_capacity(servers.len().min(8) * 2);
    for transport in [Transport::Udp, Transport::Tcp] {
        candidates.extend(servers.iter().take(8).map(|server| (*server, transport)));
    }
    // Reserve time for later resolvers and TCP alternatives rather than
    // spending the whole deadline retrying the first few silent servers.
    let budget = deadline
        .saturating_duration_since(Instant::now())
        .min(Duration::from_secs(4));
    // No 1s cap: with few candidates the cap exhausted every candidate
    // well before the shared deadline, so a resolver answering in
    // 1.5s failed outright instead of using the budget it was given.
    // Two hedged slots cover `candidates / 2` rounds in `budget`.
    let limit = budget * 2 / candidates.len().max(1) as u32;
    query_with_limit(
        &candidates,
        deadline,
        limit,
        health,
        |(server, transport), deadline| attempt(server, transport, deadline),
    )
    .await
}

pub(crate) async fn query<S: Copy + Eq + Hash, T, F, Fut>(
    servers: &[S],
    deadline: Instant,
    health: Option<&DnsServerHealth<S>>,
    query: F,
) -> Result<T, String>
where
    F: FnMut(S, Instant) -> Fut,
    Fut: Future<Output = Result<T, String>>,
{
    // Same round arithmetic as query_auto instead of a fixed 1s that
    // discarded slow-but-viable TCP resolvers with budget to spare.
    let budget = deadline
        .saturating_duration_since(Instant::now())
        .min(Duration::from_secs(4));
    let limit = budget * 2 / servers.len().max(1) as u32;
    query_with_limit(servers, deadline, limit, health, query).await
}

/// Stream exits include bounded queueing, proxy authentication and CONNECT
/// before the DNS exchange. Both candidates share the remaining four-second
/// question budget rather than a shorter limit that discards viable streams.
pub(crate) async fn query_tcp<S: Copy + Eq + Hash, T, F, Fut>(
    servers: &[S],
    deadline: Instant,
    health: Option<&DnsServerHealth<S>>,
    query: F,
) -> Result<T, String>
where
    F: FnMut(S, Instant) -> Fut,
    Fut: Future<Output = Result<T, String>>,
{
    query_with_limit(servers, deadline, Duration::from_secs(4), health, query).await
}

/// Encrypted DNS over a private packet stack: TCP, TLS and the HTTP exchange.
pub(crate) const DOH_CANDIDATE_LIMIT: Duration = Duration::from_secs(2);
/// Encrypted DNS through an HTTP/SOCKS exit additionally waits for the proxy's
/// TCP handshake, authentication and CONNECT, each a full nested round trip.
/// A SOCKS5 candidate needs six round trips before its answer, so it shares
/// the question budget like [`query_tcp`] instead of the packet-stack limit.
pub(crate) const STREAM_EXIT_DOH_CANDIDATE_LIMIT: Duration = Duration::from_secs(4);

/// Encrypted DNS includes TLS setup in its per-candidate budget. A pending
/// bootstrap family joins the same two slots without delaying a usable peer.
pub(crate) async fn query_doh<S: Copy + Eq + Hash, T, F, Fut, R>(
    servers: &[S],
    deadline: Instant,
    limit: Duration,
    health: Option<&DnsServerHealth<S>>,
    additional: R,
    query: F,
) -> Result<T, String>
where
    F: FnMut(S, Instant) -> Fut,
    Fut: Future<Output = Result<T, String>>,
    R: Future<Output = Vec<S>>,
{
    query_with_pending(
        servers,
        deadline,
        limit,
        health,
        usque_core::config::MAX_DIRECT_DNS_BOOTSTRAP_IPS,
        additional,
        query,
    )
    .await
}

async fn query_with_limit<S: Copy + Eq + Hash, T, F, Fut>(
    servers: &[S],
    deadline: Instant,
    limit: Duration,
    health: Option<&DnsServerHealth<S>>,
    query: F,
) -> Result<T, String>
where
    F: FnMut(S, Instant) -> Fut,
    Fut: Future<Output = Result<T, String>>,
{
    query_with_pending(
        servers,
        deadline,
        limit,
        health,
        servers.len(),
        std::future::ready(Vec::new()),
        query,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "candidate set, deadline, limit, health and pending family are explicit"
)]
async fn query_with_pending<S: Copy + Eq + Hash, T, F, Fut, R>(
    servers: &[S],
    deadline: Instant,
    limit: Duration,
    health: Option<&DnsServerHealth<S>>,
    max_per_batch: usize,
    additional: R,
    mut query: F,
) -> Result<T, String>
where
    F: FnMut(S, Instant) -> Fut,
    Fut: Future<Output = Result<T, String>>,
    R: Future<Output = Vec<S>>,
{
    let deadline = deadline.min(Instant::now() + Duration::from_secs(4));
    // Slots carry the candidate identity and start time so health records
    // the server that actually answered or failed. A hedged loser dropped
    // because a peer won records nothing.
    let mut first: Option<CandidateSlot<S, Fut>> = None;
    let mut second: Option<CandidateSlot<S, Fut>> = None;
    let ordered = match health {
        Some(health) => health.order(servers),
        None => servers.to_vec(),
    };
    let mut remaining: VecDeque<_> = ordered.into_iter().take(max_per_batch).collect();
    tokio::pin!(additional);
    let mut resolved = false;
    let mut next_start = Instant::now();
    let mut last = "no usable DNS servers".to_owned();
    loop {
        if Instant::now() >= deadline {
            if let Some(health) = health {
                for (server, _, _) in [&first, &second].into_iter().flatten() {
                    health.record_failure(*server);
                }
            }
            return Err("DNS query timed out".into());
        }
        let active = usize::from(first.is_some()) + usize::from(second.is_some());
        if active < 2
            && (active == 0 || Instant::now() >= next_start)
            && let Some(server) = remaining.pop_front()
        {
            let candidate_deadline = deadline.min(Instant::now() + limit);
            let future = query(server, candidate_deadline);
            let future = Box::pin(timeout_at(candidate_deadline, future));
            let slot = (server, Instant::now(), future);
            if first.is_none() {
                first = Some(slot);
            } else {
                second = Some(slot);
            }
            next_start = Instant::now() + Duration::from_millis(250);
        }
        if first.is_none() && second.is_none() && remaining.is_empty() && resolved {
            return Err(last);
        }
        let result = tokio::select! {
            _ = sleep_until(deadline) => {
                if let Some(health) = health {
                    for (server, _, _) in [&first, &second].into_iter().flatten() {
                        health.record_failure(*server);
                    }
                }
                return Err("DNS query timed out".into());
            },
            servers = &mut additional, if !resolved => {
                resolved = true;
                // Prefer the newly resolved family for the next hedge, then
                // alternate with untried peers. Each family contributes at most
                // eight addresses; exhausting the first cannot discard the other.
                let servers = match health {
                    Some(health) => health.order(&servers),
                    None => servers,
                };
                let mut servers = servers.into_iter().take(max_per_batch);
                let mut merged = VecDeque::new();
                loop {
                    match (servers.next(), remaining.pop_front()) {
                        (None, None) => break,
                        (new, old) => merged.extend(new.into_iter().chain(old)),
                    }
                }
                remaining = merged;
                continue;
            },
            _ = sleep_until(next_start), if !remaining.is_empty() && (first.is_none() || second.is_none()) => continue,
            result = wait_slot(&mut first), if first.is_some() => { let (server, started, _) = first.take().expect("slot checked"); (server, started, result) },
            result = wait_slot(&mut second), if second.is_some() => { let (server, started, _) = second.take().expect("slot checked"); (server, started, result) },
        };
        let (server, started, result) = result;
        match result {
            Ok(value) => {
                if let Some(health) = health {
                    health.record_success(server, started.elapsed());
                }
                return Ok(value);
            }
            Err(error) => {
                if let Some(health) = health {
                    health.record_failure(server);
                }
                last = error;
                next_start = Instant::now();
            }
        }
    }
}
type CandidateSlot<S, Fut> = (S, Instant, std::pin::Pin<Box<tokio::time::Timeout<Fut>>>);

async fn wait_slot<S, T, Fut>(slot: &mut Option<CandidateSlot<S, Fut>>) -> Result<T, String>
where
    Fut: Future<Output = Result<T, String>>,
{
    match slot {
        Some((_, _, future)) => future
            .await
            .unwrap_or_else(|_| Err("DNS candidate timed out".into())),
        None => std::future::pending().await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn slow_single_resolver_uses_the_shared_budget() {
        // One server => UDP+TCP candidates. The old 1s candidate cap
        // exhausted both by 1.25s of the 4s budget, failing a resolver
        // that answers in 1.5s.
        let start = Instant::now();
        let result = query_auto(
            &[1],
            start + Duration::from_secs(4),
            None,
            |server, _, _| async move {
                tokio::time::sleep(Duration::from_millis(1500)).await;
                Ok::<_, String>(server)
            },
        )
        .await;
        assert_eq!(result, Ok(1));
        assert_eq!(start.elapsed(), Duration::from_millis(1500));
    }

    #[tokio::test(start_paused = true)]
    async fn encrypted_candidates_do_not_wait_for_a_silent_bootstrap_family() {
        let start = Instant::now();
        assert_eq!(
            query_doh(
                &[1],
                start + Duration::from_secs(4),
                DOH_CANDIDATE_LIMIT,
                None,
                std::future::pending(),
                |server, _| async move { Ok(server) }
            )
            .await
            .unwrap(),
            1
        );
        assert_eq!(start.elapsed(), Duration::ZERO);
    }

    #[tokio::test(start_paused = true)]
    async fn late_bootstrap_family_can_replace_failed_or_silent_candidates() {
        for silent in [false, true] {
            let start = Instant::now();
            let additional = async {
                tokio::time::sleep(Duration::from_millis(20)).await;
                vec![2]
            };
            let result = query_doh(
                &[1],
                start + Duration::from_secs(4),
                DOH_CANDIDATE_LIMIT,
                None,
                additional,
                |server, _| async move {
                    if server == 2 {
                        Ok(2)
                    } else if silent {
                        std::future::pending().await
                    } else {
                        Err("refused".into())
                    }
                },
            )
            .await;
            assert_eq!(result, Ok(2));
            assert_eq!(
                start.elapsed(),
                Duration::from_millis(if silent { 250 } else { 20 })
            );
        }
    }

    #[tokio::test(start_paused = true)]
    async fn exhausting_the_first_family_does_not_discard_pending_bootstrap() {
        let started = std::sync::Mutex::new(Vec::new());
        let start = Instant::now();
        let result = query_doh(
            &(1..=8).collect::<Vec<_>>(),
            start + Duration::from_secs(4),
            DOH_CANDIDATE_LIMIT,
            None,
            async {
                tokio::time::sleep(Duration::from_millis(20)).await;
                vec![9]
            },
            |server, _| {
                started.lock().unwrap().push(server);
                async move {
                    if server == 9 {
                        Ok(9)
                    } else {
                        Err("refused".into())
                    }
                }
            },
        )
        .await;
        assert_eq!(result, Ok(9));
        assert_eq!(*started.lock().unwrap(), (1..=9).collect::<Vec<_>>());
        assert_eq!(start.elapsed(), Duration::from_millis(20));
    }

    #[tokio::test(start_paused = true)]
    async fn resolved_families_share_candidate_concurrency_and_deadline_limits() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let active = AtomicUsize::new(0);
        let started = std::sync::Mutex::new(Vec::new());
        struct Guard<'a>(&'a AtomicUsize);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        for silent in [false, true] {
            started.lock().unwrap().clear();
            let start = Instant::now();
            let additional = async {
                tokio::time::sleep(Duration::from_millis(20)).await;
                (11..=42).collect()
            };
            let result: Result<(), _> = query_doh(
                &(1..=8).collect::<Vec<_>>(),
                start + Duration::from_secs(3),
                DOH_CANDIDATE_LIMIT,
                None,
                additional,
                |server, _| {
                    let active = &active;
                    let started = &started;
                    async move {
                        started.lock().unwrap().push(server);
                        assert!(active.fetch_add(1, Ordering::SeqCst) < 2);
                        let _guard = Guard(active);
                        if silent {
                            std::future::pending::<()>().await;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        Err("failed".into())
                    }
                },
            )
            .await;
            assert!(result.is_err());
            assert_eq!(active.load(Ordering::SeqCst), 0);
            let started = started.lock().unwrap();
            assert_eq!(&started[..2], &[1, 11], "late family gets the next hedge");
            if silent {
                assert_eq!(start.elapsed(), Duration::from_secs(3));
                assert_eq!(started.len(), 4);
            } else {
                assert_eq!(
                    started.len(),
                    16,
                    "each family contributes at most eight candidates"
                );
                assert!(started.iter().all(|server| *server <= 18));
                assert!(start.elapsed() < Duration::from_secs(3));
            }
        }
    }

    #[tokio::test(start_paused = true)]
    async fn stream_candidates_preserve_backup_start_and_whole_question_deadline() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let active = AtomicUsize::new(0);
        let started = std::sync::Mutex::new(Vec::new());
        struct Guard<'a>(&'a AtomicUsize);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        let start = Instant::now();
        let result: Result<(), _> = query_tcp(
            &[0; 8],
            start + Duration::from_millis(2750),
            None,
            |_, deadline| {
                let active = &active;
                let started = &started;
                async move {
                    let now = Instant::now();
                    assert_eq!(deadline, start + Duration::from_millis(2750));
                    started.lock().unwrap().push(now - start);
                    assert!(active.fetch_add(1, Ordering::SeqCst) < 2);
                    let _guard = Guard(active);
                    std::future::pending().await
                }
            },
        )
        .await;
        assert!(result.is_err());
        assert_eq!(start.elapsed(), Duration::from_millis(2750));
        assert_eq!(active.load(Ordering::SeqCst), 0);
        assert_eq!(started.lock().unwrap().len(), 2);
        assert_eq!(
            started.lock().unwrap()[..2],
            [Duration::ZERO, Duration::from_millis(250)]
        );
    }
    #[tokio::test(start_paused = true)]
    async fn silent_early_resolvers_do_not_starve_the_fifth_server() {
        let start = Instant::now();
        let result = query_auto(
            &[1, 2, 3, 4, 5, 6, 7, 8],
            start + Duration::from_secs(4),
            None,
            |server, transport, _| async move {
                if server == 5 && transport == Transport::Udp {
                    Ok(5)
                } else {
                    std::future::pending().await
                }
            },
        )
        .await
        .unwrap();
        assert_eq!(result, 5);
        assert!(start.elapsed() <= Duration::from_secs(2));
    }
    #[tokio::test(start_paused = true)]
    async fn automatic_tcp_hedge_preserves_udp_and_backup_server_precedence() {
        let start = Instant::now();
        let response = query_auto(
            &[1],
            start + Duration::from_secs(4),
            None,
            |_, transport, _| async move {
                match transport {
                    Transport::Udp => std::future::pending().await,
                    Transport::Tcp => Ok(Vec::<u8>::new()), // valid negative DNS answer
                }
            },
        )
        .await
        .unwrap();
        assert!(response.is_empty());
        assert_eq!(start.elapsed(), Duration::from_millis(250));
        let start = Instant::now();
        assert_eq!(
            query_auto(
                &[1, 2],
                start + Duration::from_secs(4),
                None,
                |server, transport, _| async move {
                    assert_eq!(transport, Transport::Udp);
                    if server == 1 {
                        std::future::pending().await
                    } else {
                        Ok(2)
                    }
                }
            )
            .await
            .unwrap(),
            2
        );
        assert_eq!(start.elapsed(), Duration::from_millis(250));
        let start = Instant::now();
        assert_eq!(
            query_auto(
                &[1],
                start + Duration::from_secs(4),
                None,
                |_, transport, _| async move {
                    match transport {
                        Transport::Udp => {
                            tokio::time::sleep(Duration::from_millis(400)).await;
                            Ok(1)
                        }
                        Transport::Tcp => Err("refused".into()),
                    }
                }
            )
            .await
            .unwrap(),
            1
        );
        assert_eq!(start.elapsed(), Duration::from_millis(400));
    }

    #[tokio::test(start_paused = true)]
    async fn auto_servers_and_protocols_share_two_slots_and_one_deadline() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let active = AtomicUsize::new(0);
        let tcp = AtomicUsize::new(0);
        struct Guard<'a>(&'a AtomicUsize);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        let start = Instant::now();
        let result: Result<(), _> = query_auto(
            &[0; 8],
            start + Duration::from_secs(4),
            None,
            |_, transport, _| {
                let active = &active;
                let tcp = &tcp;
                async move {
                    assert!(active.fetch_add(1, Ordering::SeqCst) < 2);
                    let _guard = Guard(active);
                    if transport == Transport::Tcp {
                        tcp.fetch_add(1, Ordering::SeqCst);
                    }
                    std::future::pending().await
                }
            },
        )
        .await;
        assert!(result.is_err());
        assert_eq!(start.elapsed(), Duration::from_secs(4));
        assert_eq!(active.load(Ordering::SeqCst), 0);
        assert!(tcp.load(Ordering::SeqCst) > 0);
    }
    #[tokio::test(start_paused = true)]
    async fn empty_expired_and_single_candidate_bounds() {
        let start = Instant::now();
        let no_io = |_: u8, _| async {
            panic!("unusable list must not perform I/O");
            #[allow(unreachable_code)]
            Ok::<(), String>(())
        };
        assert!(
            query(&[], start + Duration::from_secs(4), None, no_io)
                .await
                .is_err()
        );
        assert!(query(&[1], start, None, no_io).await.is_err());
        assert_eq!(start.elapsed(), Duration::ZERO);
        assert!(
            query::<_, (), _, _>(&[1], start + Duration::from_secs(4), None, |_, _| {
                std::future::pending()
            })
            .await
            .is_err()
        );
        // A single candidate gets the whole shared budget; the old 1s
        // cap discarded slow-but-viable resolvers with budget to spare.
        assert_eq!(start.elapsed(), Duration::from_secs(4));
    }
    #[tokio::test(start_paused = true)]
    async fn failed_candidates_are_replaced_immediately() {
        let start = Instant::now();
        assert_eq!(
            query(
                &[1, 2],
                start + Duration::from_secs(4),
                None,
                |n, _| async move { if n == 1 { Err("failed".into()) } else { Ok(7) } }
            )
            .await
            .unwrap(),
            7
        );
        assert_eq!(start.elapsed(), Duration::ZERO);
    }
    #[tokio::test(start_paused = true)]
    async fn silent_primary_does_not_delay_a_valid_negative_backup() {
        let start = Instant::now();
        let answer = query(
            &[1, 2, 3],
            start + Duration::from_secs(4),
            None,
            |server, _| async move {
                if server == 1 {
                    std::future::pending().await
                } else {
                    assert_eq!(server, 2);
                    Ok(Vec::<u8>::new())
                }
            },
        )
        .await
        .unwrap();
        assert!(answer.is_empty());
        assert_eq!(start.elapsed(), Duration::from_millis(250));
    }
    #[tokio::test(start_paused = true)]
    async fn concurrency_deadline_and_loser_cleanup_are_bounded() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let active = AtomicUsize::new(0);
        struct Guard<'a>(&'a AtomicUsize);
        impl Drop for Guard<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        let start = Instant::now();
        let result: Result<(), _> = query(
            &[0; 16],
            start + Duration::from_secs(4),
            None,
            |_, _| async {
                let count = active.fetch_add(1, Ordering::SeqCst) + 1;
                let _guard = Guard(&active);
                assert!(count <= 2);
                std::future::pending().await
            },
        )
        .await;
        assert!(result.is_err());
        assert_eq!(start.elapsed(), Duration::from_secs(4));
        assert_eq!(active.load(Ordering::SeqCst), 0);
    }

    #[tokio::test(start_paused = true)]
    async fn health_orders_by_latency_and_cools_down_repeat_failures() {
        let health = DnsServerHealth::<u8>::new();
        // Unknown servers keep configured order.
        assert_eq!(health.order(&[1, 2, 3]), [1, 2, 3]);
        health.record_success(1, Duration::from_millis(900));
        health.record_success(2, Duration::from_millis(40));
        assert_eq!(health.order(&[1, 2, 3]), [2, 3, 1]);
        // One failure penalizes but does not cool down; the second does.
        health.record_failure(2);
        assert_eq!(health.order(&[1, 2, 3]), [3, 2, 1]);
        health.record_failure(2);
        assert_eq!(
            health.order(&[1, 2, 3]),
            [3, 1, 2],
            "cooling server goes last"
        );
        // Cooling never excludes: it is still in the candidate list.
        assert_eq!(health.order(&[2]), [2]);
        // Success clears failures and cooldown immediately.
        health.record_success(2, Duration::from_millis(30));
        assert_eq!(health.order(&[1, 2, 3]), [2, 3, 1]);
        // A scope change (new physical network) drops prior records.
        health.sync_scope(7);
        assert_eq!(health.order(&[1, 2, 3]), [1, 2, 3]);
        health.record_failure(1);
        health.record_failure(1);
        health.sync_scope(7);
        assert_eq!(health.order(&[1, 2]), [2, 1], "same scope keeps records");
        health.sync_scope(8);
        assert_eq!(health.order(&[1, 2]), [1, 2]);
    }

    #[tokio::test(start_paused = true)]
    async fn hedged_query_prefers_the_healthy_server_next_time() {
        let health = DnsServerHealth::<u8>::new();
        let started = std::sync::Mutex::new(Vec::new());
        for round in 0..2 {
            let result = query(
                &[1, 2],
                Instant::now() + Duration::from_secs(4),
                Some(&health),
                |server, _| {
                    started.lock().unwrap().push(server);
                    async move {
                        if server == 1 {
                            Err("refused".into())
                        } else {
                            Ok(2)
                        }
                    }
                },
            )
            .await
            .unwrap();
            assert_eq!(result, 2);
            if round == 0 {
                assert_eq!(*started.lock().unwrap(), [1, 2]);
            }
        }
        // Server 1 failed once, so round two starts with server 2 and
        // never needs the failing primary.
        assert_eq!(*started.lock().unwrap(), [1, 2, 2]);
    }
}
