//! Bounded, flow-pinned CONNECT-IP connections. A failed member degrades
//! the set to the survivors (flows re-pin only off the dead lane) and,
//! when a replenisher is installed, is redialed in the background with
//! backoff so a long-lived pool returns to its configured width instead
//! of shrinking monotonically until the last member dies. The supervisor
//! owns recovery only when the last member is gone. With the default of
//! eight members, all-or-nothing made pool survival the product of
//! eight independent survivals. Routing adaptively activates
//! 2..=members of the surviving lanes by offered load (see
//! `LaneScaler`); inactive members stay connected.
use std::collections::HashMap;
use std::future::{Future, poll_fn};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::pin::Pin;
use std::sync::Arc;
use std::task::Poll;
use std::time::{Duration, Instant};

use tokio::sync::{Notify, mpsc, oneshot, watch};
use tokio::task::{AbortHandle, JoinHandle, JoinSet};
use tokio_util::sync::CancellationToken;
use tokio_util::task::AbortOnDropHandle;
use usque_core::{AddressFamily, Transport};
use usque_protocol::{IpAddressRange, IpPrefix, PeerNetworkState};

use crate::endpoint_race::RaceConnection;
use crate::h2::TransportError;
use crate::netstack::{RuntimePath, apply_peer_network_state};
use crate::packet_batch::{PACKET_BATCH_CHANNEL_CAPACITY, PacketBatch, PacketBatchResult};
use crate::packet_mux::{FragmentKey, PoolPacketKey, pool_packet_key};
use crate::tcp_packet_budget::H3PacketBudget;
use crate::tunnel::{
    BatchSendFuture, MasqueDriver, MasqueReceiveHalf, MasqueSendHalf, MasqueTunnel,
};

const FRAGMENTS: usize = 1024;
const FRAGMENT_IDLE: Duration = Duration::from_secs(60);
/// How long an in-flight batch may still finish after a member dies
/// before it is dropped. A dead lane's send normally errors as soon as
/// its actor exits and healthy lanes accept immediately; the grace only
/// bounds a send half that never observes the exit. It stays well below
/// the caller's packet-send timeout so a congested-but-healthy batch is
/// not converted into a whole-tunnel reconnect by an unrelated death.
const MEMBER_DEATH_SEND_GRACE: Duration = Duration::from_secs(5);
/// Delay before the first replenishment dial after a member death (or a
/// degraded start). Long enough that a dying path is not instantly
/// redialed, short enough that the pool is whole again within a couple
/// of seconds of a transient loss. Later failures back off through
/// `usque_core::recovery::supervisor_retry_delay` (1 s fast tier, 5 s
/// ceiling); one dial at a time, so replenishment never bursts.
const REPLENISH_FIRST_DELAY: Duration = Duration::from_secs(1);
/// Stagger between successful replenishment dials when several lanes
/// are missing, matching the startup member stagger's intent.
const REPLENISH_STAGGER: Duration = Duration::from_millis(250);

/// Redials one pool member on the proven endpoint/transport. The
/// cancellation token is the pool manager's: a dial must stop when the
/// pool stops. Returning a nested pool or another transport is a
/// contract violation and the member is rejected.
pub(crate) type LaneReplenisher = Arc<
    dyn Fn(
            CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<MasqueTunnel, TransportError>> + Send>>
        + Send
        + Sync,
>;
const MAX_LANES: usize = usque_core::MAX_MASQUE_CONNECTIONS as usize;

/// Adaptive lane activation bounds. The configured member count stays
/// the ceiling and every member stays connected; the scaler only
/// chooses how many surviving lanes new batches may route over.
/// Concentrating light traffic on two lanes keeps their congestion
/// windows and pacing warm instead of spreading a trickle across eight
/// cold ones, while sustained load opens lanes up to the configured
/// count for aggregate window. Two is the floor so one lane's stall
/// never serializes the pool.
const MIN_ACTIVE_LANES: usize = 2;
/// Offered-load window for a scale decision.
const LANE_SCALE_WINDOW: Duration = Duration::from_millis(250);
/// A window gap longer than this is idle time, not low-load evidence:
/// it resets the window without scaling down, so the first burst after
/// idle keeps the lanes it had and is judged on its own window.
const LANE_IDLE_GAP: Duration = Duration::from_secs(2);
/// Per-lane offered-load targets. Either signal can open lanes: bytes
/// for bulk upload, packets for download-heavy traffic whose uplink is
/// mostly small inner ACKs (packet rate tracks the returning flow
/// count better than byte rate there).
const LANE_TARGET_BYTES_PER_SECOND: u64 = 2_500_000;
const LANE_TARGET_PACKETS_PER_SECOND: u64 = 1_500;
/// Sustained low load required before retiring one lane. Scale-down
/// re-pins the retired lane's flows, so it is deliberately slow and
/// one lane at a time; scale-up is immediate because load is already
/// queueing against the current lanes.
const LANE_SCALE_DOWN_AFTER: Duration = Duration::from_secs(3);

/// Chooses how many surviving lanes batches may route over, from the
/// offered uplink load the manager actually sees. Pure state machine:
/// the manager feeds it batch sizes and reads `active`.
struct LaneScaler {
    active: usize,
    window_start: Instant,
    window_bytes: u64,
    window_packets: u64,
    low_since: Option<Instant>,
}

impl LaneScaler {
    fn new(now: Instant) -> Self {
        Self {
            active: MIN_ACTIVE_LANES,
            window_start: now,
            window_bytes: 0,
            window_packets: 0,
            low_since: None,
        }
    }

    /// Records one offered batch and re-evaluates at window boundaries.
    /// `ceiling` is the surviving member count (never above the
    /// configured count, which bounds `members`).
    fn observe(&mut self, bytes: usize, packets: usize, ceiling: usize, now: Instant) {
        let ceiling = ceiling.max(1);
        self.active = self.active.clamp(MIN_ACTIVE_LANES.min(ceiling), ceiling);
        let elapsed = now.saturating_duration_since(self.window_start);
        if elapsed > LANE_IDLE_GAP {
            self.window_start = now;
            self.window_bytes = 0;
            self.window_packets = 0;
            self.low_since = None;
        }
        self.window_bytes = self.window_bytes.saturating_add(bytes as u64);
        self.window_packets = self.window_packets.saturating_add(packets as u64);
        let elapsed = now.saturating_duration_since(self.window_start);
        if elapsed < LANE_SCALE_WINDOW {
            return;
        }
        let seconds = elapsed.as_secs_f64();
        let load_lanes = (self.window_bytes as f64 / seconds / LANE_TARGET_BYTES_PER_SECOND as f64)
            .max(self.window_packets as f64 / seconds / LANE_TARGET_PACKETS_PER_SECOND as f64);
        let desired = (load_lanes.ceil() as usize).clamp(MIN_ACTIVE_LANES.min(ceiling), ceiling);
        self.window_start = now;
        self.window_bytes = 0;
        self.window_packets = 0;
        if desired > self.active {
            self.active = desired;
            self.low_since = None;
        } else if desired < self.active {
            // Hysteresis: only retire a lane when load fits the
            // smaller set with headroom, sustained. Without the
            // headroom factor, load hovering at a boundary would flap
            // a lane (and re-pin its flows) every few seconds.
            if load_lanes <= 0.6 * (self.active - 1) as f64 {
                let low_since = *self.low_since.get_or_insert(now);
                if now.saturating_duration_since(low_since) >= LANE_SCALE_DOWN_AFTER {
                    self.active -= 1;
                    self.low_since = None;
                }
            } else {
                self.low_since = None;
            }
        } else {
            self.low_since = None;
        }
    }

    /// Routing mask: the first `active` surviving lanes. Dead lanes
    /// stay unroutable regardless; survivors beyond the active count
    /// keep their connections (and receive path) but take no new
    /// batches until load opens them.
    fn routable(&self, alive: &[bool]) -> [bool; MAX_LANES] {
        let mut mask = [false; MAX_LANES];
        let mut remaining = self.active;
        for (lane, alive) in alive.iter().enumerate() {
            if *alive && remaining > 0 {
                mask[lane] = true;
                remaining -= 1;
            }
        }
        mask
    }
}

struct FlowRouter {
    count: usize,
    fragments: HashMap<FragmentKey, (usize, Instant)>,
}

impl FlowRouter {
    fn new(count: usize) -> Self {
        Self {
            count,
            fragments: HashMap::new(),
        }
    }

    fn lane(&mut self, packet: &[u8], now: Instant, alive: &[bool]) -> Option<usize> {
        // Surviving lanes keep their indices, so flows pinned to them do
        // not move when another member dies; only dead-lane flows re-pin.
        // This runs per packet: count/index survivors in place instead of
        // allocating a survivor list for every packet in the batch.
        let survivor_count = alive.iter().filter(|alive| **alive).count();
        let first = alive.iter().position(|alive| *alive)?;
        let remap = |lane: usize, hash: u64| {
            if alive.get(lane).copied().unwrap_or(false) {
                lane
            } else {
                let index = (hash % survivor_count as u64) as usize;
                alive
                    .iter()
                    .enumerate()
                    .filter_map(|(lane, alive)| alive.then_some(lane))
                    .nth(index)
                    .expect("index is below the survivor count")
            }
        };
        match pool_packet_key(packet) {
            Some(PoolPacketKey::Flow { hash, fragment }) => {
                let lane = remap((hash % self.count as u64) as usize, hash);
                if let Some(fragment) = fragment {
                    // Prune only when admission needs the room; a full-table
                    // retain per fragmented packet is O(table) on the hot
                    // path. Lookups already ignore expired entries.
                    if self.fragments.len() >= FRAGMENTS && !self.fragments.contains_key(&fragment)
                    {
                        self.fragments.retain(|_, (_, seen)| {
                            now.saturating_duration_since(*seen) < FRAGMENT_IDLE
                        });
                        if self.fragments.len() >= FRAGMENTS {
                            return None;
                        }
                    }
                    self.fragments.insert(fragment, (lane, now));
                }
                Some(lane)
            }
            Some(PoolPacketKey::Fragment(fragment)) => self
                .fragments
                .get(&fragment)
                .filter(|(_, seen)| now.saturating_duration_since(*seen) < FRAGMENT_IDLE)
                .map(|(lane, _)| {
                    if alive.get(*lane).copied().unwrap_or(false) {
                        *lane
                    } else {
                        // Deterministic for every fragment of the datagram.
                        first
                    }
                }),
            // Non-flow control traffic stays on the primary survivor.
            None => Some(first),
        }
    }
}

fn allowed_families<'a>(
    states: impl IntoIterator<Item = &'a PeerNetworkState>,
    transport: Transport,
    family: AddressFamily,
    addresses: (Ipv4Addr, Ipv6Addr),
) -> RuntimePath {
    // By reference: this runs per send batch, and cloning every member's
    // PeerNetworkState (route/assignment vectors) was pure hot-path waste.
    states.into_iter().fold(
        RuntimePath {
            transport,
            endpoint_family: family,
            ipv4_available: true,
            ipv6_available: true,
        },
        |path, state| apply_peer_network_state(path, state, addresses.0, addresses.1),
    )
}

/// Conservative path over surviving members without cloning their states.
fn survivor_path(
    controls: &[Option<watch::Receiver<PeerNetworkState>>],
    alive: &[bool],
    transport: Transport,
    family: AddressFamily,
    addresses: (Ipv4Addr, Ipv6Addr),
) -> RuntimePath {
    let mut path = RuntimePath {
        transport,
        endpoint_family: family,
        ipv4_available: true,
        ipv6_available: true,
    };
    for (control, alive) in controls.iter().zip(alive) {
        if *alive && let Some(control) = control {
            path = apply_peer_network_state(path, &control.borrow(), addresses.0, addresses.1);
        }
    }
    path
}

fn control_for(path: RuntimePath, addresses: (Ipv4Addr, Ipv6Addr)) -> PeerNetworkState {
    let mut state = PeerNetworkState {
        assignments_advertised: true,
        routes_advertised: true,
        ..Default::default()
    };
    if path.ipv4_available {
        state.assigned_addresses.push(IpPrefix {
            request_id: 0,
            address: IpAddr::V4(addresses.0),
            prefix_len: 32,
        });
        state.available_routes.push(IpAddressRange {
            start: IpAddr::V4(Ipv4Addr::UNSPECIFIED),
            end: IpAddr::V4(Ipv4Addr::BROADCAST),
            protocol: 0,
        });
    }
    if path.ipv6_available {
        state.assigned_addresses.push(IpPrefix {
            request_id: 0,
            address: IpAddr::V6(addresses.1),
            prefix_len: 128,
        });
        state.available_routes.push(IpAddressRange {
            start: IpAddr::V6(Ipv6Addr::UNSPECIFIED),
            end: IpAddr::V6(Ipv6Addr::from(u128::MAX)),
            protocol: 0,
        });
    }
    state
}

fn minimum_budget<'a>(
    budgets: impl IntoIterator<Item = &'a watch::Receiver<Option<H3PacketBudget>>>,
) -> Option<H3PacketBudget> {
    let mut budgets = budgets.into_iter().peekable();
    budgets.peek()?;
    Some(budgets.fold(
        H3PacketBudget {
            limit: usize::MAX,
            confirmed: true,
        },
        |mut result, rx| {
            let value = rx.borrow().unwrap_or(H3PacketBudget {
                limit: 128,
                confirmed: false,
            });
            result.limit = result.limit.min(value.limit);
            result.confirmed &= value.confirmed;
            result
        },
    ))
}

pub(crate) struct ParallelTunnel {
    members: Vec<MasqueTunnel>,
    family: AddressFamily,
    addresses: (Ipv4Addr, Ipv6Addr),
    control: watch::Sender<PeerNetworkState>,
    budget: watch::Sender<Option<H3PacketBudget>>,
    budgets: Vec<Option<watch::Receiver<Option<H3PacketBudget>>>>,
    /// Configured pool width. May exceed the initial member count when
    /// startup extras degraded; the manager replenishes up to it.
    target_members: usize,
    replenisher: Option<LaneReplenisher>,
}

impl ParallelTunnel {
    pub(crate) fn new(
        members: Vec<MasqueTunnel>,
        family: AddressFamily,
        addresses: (Ipv4Addr, Ipv6Addr),
    ) -> Self {
        assert!((2..=usize::from(usque_core::MAX_MASQUE_CONNECTIONS)).contains(&members.len()));
        let states: Vec<_> = members.iter().map(MasqueTunnel::control_state).collect();
        let path = allowed_families(states.iter(), members[0].transport(), family, addresses);
        // Aligned with members so a dead member's budget stops
        // constraining the survivors.
        let budgets: Vec<_> = members.iter().map(MasqueTunnel::packet_budget).collect();
        let target_members = members.len();
        Self {
            control: watch::channel(control_for(path, addresses)).0,
            budget: watch::channel(minimum_budget(budgets.iter().flatten())).0,
            members,
            family,
            addresses,
            budgets,
            target_members,
            replenisher: None,
        }
    }

    /// Installs background lane replenishment up to `target_members`
    /// (the configured width, at least the initial member count).
    /// Without this the pool only ever shrinks: one transient member
    /// loss permanently costs throughput and redundancy, and a pool
    /// that started degraded never recovers its width.
    pub(crate) fn with_replenisher(
        mut self,
        target_members: usize,
        replenisher: LaneReplenisher,
    ) -> Self {
        assert!(
            (self.members.len()..=MAX_LANES).contains(&target_members),
            "replenishment target must cover the initial members within the lane cap"
        );
        self.target_members = target_members;
        self.replenisher = Some(replenisher);
        self
    }

    pub(crate) fn transport(&self) -> Transport {
        self.members[0].transport()
    }
    pub(crate) fn control_state(&self) -> PeerNetworkState {
        self.control.borrow().clone()
    }
    pub(crate) fn packet_budget(&self) -> Option<watch::Receiver<Option<H3PacketBudget>>> {
        self.budgets
            .iter()
            .any(Option::is_some)
            .then(|| self.budget.subscribe())
    }
    pub(crate) fn activate_network_quality(&self) {
        // Every member, not just lane 0: if lane 0 later dies, survivors
        // must already be promoted or their quality telemetry stays dark.
        for member in &self.members {
            member.activate_network_quality();
        }
    }
    pub(crate) fn is_alive(&self) -> bool {
        self.members.iter().any(RaceConnection::is_alive)
    }
    pub(crate) async fn shutdown(self) {
        // Concurrent and bounded: sequential unbounded shutdown let one
        // stuck member hold race-loser cleanup (and the winner) hostage.
        let mut tasks = JoinSet::new();
        for member in self.members {
            tasks.spawn(async move {
                crate::endpoint_race::shutdown_bounded(member).await;
            });
        }
        while tasks.join_next().await.is_some() {}
    }

    pub(crate) fn into_parts(
        self,
    ) -> (
        MasqueSendHalf,
        MasqueReceiveHalf,
        MasqueDriver,
        Option<watch::Receiver<PeerNetworkState>>,
    ) {
        let transport = self.transport();
        let target_members = self.target_members;
        let replenisher = self.replenisher;
        let cancel = CancellationToken::new();
        let (outgoing, commands) = mpsc::channel(PACKET_BATCH_CHANNEL_CAPACITY);
        let (incoming, receive) = mpsc::channel(PACKET_BATCH_CHANNEL_CAPACITY);
        let control_updates = self.control.subscribe();
        let mut children = JoinSet::new();
        let mut child_kinds: HashMap<tokio::task::Id, ChildKind> = HashMap::new();
        // Fixed slots up to the configured width: a dead lane's slot is
        // reused by its replacement, so indices (and survivor flow
        // pinning) stay stable and the pool cannot grow without bound
        // over a long connection.
        let mut sends: Vec<Option<MasqueSendHalf>> = Vec::with_capacity(target_members);
        let mut controls: Vec<Option<watch::Receiver<PeerNetworkState>>> =
            Vec::with_capacity(target_members);
        let mut aborts: Vec<Option<AbortHandle>> = Vec::with_capacity(target_members);
        let mut budgets: Vec<Option<watch::Receiver<Option<H3PacketBudget>>>> =
            Vec::with_capacity(target_members);
        let changed = Arc::new(Notify::new());
        for (index, member) in self.members.into_iter().enumerate() {
            let slot = spawn_member_children(
                &mut children,
                &mut child_kinds,
                &incoming,
                &changed,
                &cancel,
                index,
                member,
            );
            sends.push(Some(slot.send));
            controls.push(Some(slot.control));
            aborts.push(Some(slot.abort));
            budgets.push(slot.budget);
        }
        while sends.len() < target_members {
            sends.push(None);
            controls.push(None);
            aborts.push(None);
            budgets.push(None);
        }
        let manager_cancel = cancel.clone();
        let task = tokio::spawn(async move {
            let mut router = FlowRouter::new(sends.len());
            let mut commands = commands;
            let mut alive: Vec<bool> = sends.iter().map(Option::is_some).collect();
            let mut lane_scaler = LaneScaler::new(Instant::now());
            let mut first_failure: Option<TransportError> = None;
            let mut published_path: Option<RuntimePath> = None;
            // Replenishment state: at most one dial in flight, failures
            // back off, and a terminal/pin failure disables it (the
            // supervisor owns those recoveries; redialing them in a
            // loop would only hammer the endpoint).
            let mut replenisher = replenisher;
            let mut replenish_at: Option<tokio::time::Instant> = None;
            let mut replenish_failures = 0u32;
            let mut dialing = false;
            let mut dial_abort: Option<AbortHandle> = None;
            let (dial_tx, mut dial_rx) = mpsc::channel::<Result<MasqueTunnel, TransportError>>(1);
            let result = loop {
                // Control and budget are conservative over survivors only;
                // a dead member must not restrict the rest forever.
                let path = survivor_path(&controls, &alive, transport, self.family, self.addresses);
                // control_for allocates route vectors; only rebuild when
                // the conservative path actually changed.
                if published_path != Some(path) {
                    let next = control_for(path, self.addresses);
                    published_path = Some(path);
                    if *self.control.borrow() != next {
                        self.control.send_replace(next);
                    }
                }
                self.budget.send_if_modified(|state| {
                    let next = minimum_budget(
                        budgets
                            .iter()
                            .zip(&alive)
                            .filter(|(_, alive)| **alive)
                            .filter_map(|(budget, _)| budget.as_ref()),
                    );
                    if *state == next {
                        false
                    } else {
                        *state = next;
                        true
                    }
                });
                if replenisher.is_some()
                    && !dialing
                    && replenish_at.is_none()
                    && alive.iter().filter(|alive| **alive).count() < target_members
                {
                    let delay = if replenish_failures == 0 {
                        REPLENISH_FIRST_DELAY
                    } else {
                        usque_core::recovery::supervisor_retry_delay(replenish_failures)
                    };
                    replenish_at = Some(tokio::time::Instant::now() + delay);
                }
                tokio::select! {
                    biased;
                    _ = manager_cancel.cancelled() => break Ok(()),
                    _ = tokio::time::sleep_until(
                        replenish_at.unwrap_or_else(tokio::time::Instant::now),
                    ), if replenish_at.is_some() && !dialing => {
                        replenish_at = None;
                        if let Some(replenisher) = &replenisher {
                            dialing = true;
                            let replenisher = Arc::clone(replenisher);
                            let dial_tx = dial_tx.clone();
                            let dial_cancel = manager_cancel.child_token();
                            let handle = tokio::spawn(async move {
                                let result = replenisher(dial_cancel).await;
                                let _ = dial_tx.send(result).await;
                            });
                            dial_abort = Some(handle.abort_handle());
                        }
                    },
                    result = dial_rx.recv(), if dialing => {
                        dialing = false;
                        dial_abort = None;
                        match result {
                            Some(Ok(member))
                                if member.transport() == transport
                                    && !matches!(member, MasqueTunnel::Parallel(_))
                                    && crate::endpoint_race::RaceConnection::is_alive(&member) =>
                            {
                                member.activate_network_quality();
                                let lane = alive
                                    .iter()
                                    .position(|alive| !*alive)
                                    .expect("a dial only starts with a free slot");
                                let slot = spawn_member_children(
                                    &mut children,
                                    &mut child_kinds,
                                    &incoming,
                                    &changed,
                                    &manager_cancel,
                                    lane,
                                    member,
                                );
                                sends[lane] = Some(slot.send);
                                controls[lane] = Some(slot.control);
                                aborts[lane] = Some(slot.abort);
                                budgets[lane] = slot.budget;
                                alive[lane] = true;
                                replenish_failures = 0;
                                tracing::info!(
                                    lane,
                                    alive = alive.iter().filter(|alive| **alive).count(),
                                    target = target_members,
                                    "parallel MASQUE member replenished"
                                );
                                if alive.iter().filter(|alive| **alive).count()
                                    < target_members
                                {
                                    replenish_at = Some(
                                        tokio::time::Instant::now() + REPLENISH_STAGGER,
                                    );
                                }
                            }
                            Some(Ok(member)) => {
                                // Wrong transport, nested pool, or dead
                                // on arrival: never route over it.
                                crate::endpoint_race::shutdown_bounded(member).await;
                                replenish_failures = replenish_failures.saturating_add(1);
                                tracing::warn!(
                                    failures = replenish_failures,
                                    "parallel MASQUE replenishment member rejected"
                                );
                            }
                            Some(Err(error)) => {
                                replenish_failures = replenish_failures.saturating_add(1);
                                let decision = crate::recovery_policy::RecoveryDecision::for_failure(
                                    &error.failure(None, None),
                                );
                                if decision != crate::recovery_policy::RecoveryDecision::Retry {
                                    replenisher = None;
                                    tracing::warn!(
                                        %error,
                                        "parallel MASQUE replenishment disabled; supervisor owns this failure"
                                    );
                                } else {
                                    tracing::debug!(
                                        %error,
                                        failures = replenish_failures,
                                        "parallel MASQUE replenishment dial failed; backing off"
                                    );
                                }
                            }
                            None => {
                                replenish_failures = replenish_failures.saturating_add(1);
                            }
                        }
                    },
                    child = children.join_next() => {
                        if let Some(error) = note_child_exit(
                            child,
                            &child_kinds,
                            &mut alive,
                            &mut sends,
                            &mut aborts,
                            &mut first_failure,
                        ) {
                            break Err(error);
                        }
                    },
                    _ = changed.notified() => {},
                    request = commands.recv() => {
                        let Some(SendRequest { batch, completion }) = request else { break Ok(()); };
                        let path =
                            survivor_path(&controls, &alive, transport, self.family, self.addresses);
                        // Adaptive activation: judge offered load, then
                        // route this batch over the first `active`
                        // surviving lanes. Control/budget above stay
                        // conservative over every survivor.
                        lane_scaler.observe(
                            batch.bytes(),
                            batch.len(),
                            alive.iter().filter(|alive| **alive).count(),
                            Instant::now(),
                        );
                        let routable = lane_scaler.routable(&alive);
                        let (mut outcome, terminal, died) = {
                        let send = send_batch(
                            &sends,
                            &mut router,
                            &routable[..alive.len()],
                            batch,
                            path,
                        );
                        tokio::pin!(send);
                        let mut terminal = None;
                        // Deaths are recorded, not applied, while the send
                        // future borrows `sends`/`alive`; they are applied
                        // as soon as it is dropped below.
                        let mut died: Vec<(usize, TransportError)> = Vec::new();
                        // A member death must not error this batch: the
                        // caller treats any send error as a whole-tunnel
                        // reconnect, defeating degrade-to-survivors. The
                        // dead lane's own send resolves with an error once
                        // its actor exits, and healthy lanes still accept
                        // their share, so keep polling the send. Only if it
                        // cannot finish promptly after a death (a lane whose
                        // send half never observes the exit) fall back to
                        // dropping the batch.
                        let mut death_grace: Option<tokio::time::Instant> = None;
                        let outcome = loop {
                            tokio::select! {
                                biased;
                                _ = manager_cancel.cancelled() => {
                                    break SendBatchOutcome::failed(
                                        TransportError::TunnelClosed,
                                    );
                                },
                                child = children.join_next() => match child {
                                    Some(Ok((ChildKind::Member(lane), result))) => {
                                        if alive.get(lane).copied().unwrap_or(false)
                                            && !died.iter().any(|(dead, _)| *dead == lane)
                                        {
                                            died.push((
                                                lane,
                                                result.err().unwrap_or(
                                                    TransportError::TunnelClosed,
                                                ),
                                            ));
                                            death_grace.get_or_insert_with(|| {
                                                tokio::time::Instant::now()
                                                    + MEMBER_DEATH_SEND_GRACE
                                            });
                                        }
                                    }
                                    Some(Ok((ChildKind::Watch, _))) => {}
                                    Some(Err(error)) => {
                                        if let Some(ChildKind::Member(lane)) =
                                            child_kinds.get(&error.id()).copied()
                                        {
                                            if alive.get(lane).copied().unwrap_or(false)
                                                && !died.iter().any(|(dead, _)| *dead == lane)
                                            {
                                                died.push((
                                                    lane,
                                                    TransportError::Driver(error.to_string()),
                                                ));
                                                death_grace.get_or_insert_with(|| {
                                                    tokio::time::Instant::now()
                                                        + MEMBER_DEATH_SEND_GRACE
                                                });
                                            }
                                        } else {
                                            terminal = Some(TransportError::Driver(
                                                error.to_string(),
                                            ));
                                            break SendBatchOutcome::failed(
                                                TransportError::TunnelClosed,
                                            );
                                        }
                                    }
                                    None => {
                                        terminal = Some(TransportError::TunnelClosed);
                                        break SendBatchOutcome::failed(
                                            TransportError::TunnelClosed,
                                        );
                                    }
                                },
                                _ = tokio::time::sleep_until(
                                    death_grace.unwrap_or_else(tokio::time::Instant::now),
                                ), if death_grace.is_some() => {
                                    // Drop the batch, not the pool: an Err
                                    // here makes the caller reconnect the
                                    // whole tunnel, defeating degrade-to-
                                    // survivors. The manager converts this
                                    // to Err only if no lane survives.
                                    break SendBatchOutcome {
                                        result: Ok(PacketBatchResult::default()),
                                        failures: Vec::new(),
                                    };
                                },
                                outcome = &mut send => break outcome,
                            }
                        };
                        (outcome, terminal, died)
                        };
                        for (lane, error) in died {
                            if first_failure.is_none() {
                                first_failure = Some(TransportError::TunnelClosed);
                            }
                            mark_member_dead(lane, &mut alive, &mut sends, &mut aborts, &error);
                        }
                        if !manager_cancel.is_cancelled() {
                            for (lane, error) in &outcome.failures {
                                if !lane_failure_is_terminal(error) {
                                    // Congestion / one bad packet is not
                                    // member death; retiring the lane
                                    // permanently shrinks the pool under
                                    // exactly the load it exists for.
                                    continue;
                                }
                                mark_member_dead(
                                    *lane,
                                    &mut alive,
                                    &mut sends,
                                    &mut aborts,
                                    error,
                                );
                                if first_failure.is_none() {
                                    first_failure = Some(TransportError::TunnelClosed);
                                }
                            }
                        }
                        if outcome.result.is_ok()
                            && terminal.is_none()
                            && !manager_cancel.is_cancelled()
                            && !alive.iter().any(|alive| *alive)
                        {
                            outcome.result = Err(TransportError::TunnelClosed);
                        }
                        let _ = completion.send(outcome.result);
                        if manager_cancel.is_cancelled() {
                            break Ok(());
                        }
                        if let Some(error) = terminal {
                            break Err(error);
                        }
                        if !alive.iter().any(|alive| *alive) {
                            break Err(first_failure
                                .take()
                                .unwrap_or(TransportError::TunnelClosed));
                        }
                    }
                }
            };
            manager_cancel.cancel();
            if let Some(handle) = dial_abort {
                handle.abort();
            }
            for send in sends.iter_mut().flatten() {
                send.close();
            }
            for handle in aborts.into_iter().flatten() {
                handle.abort();
            }
            // Joining the driver waits is the socket/lease cleanup barrier.
            while children.join_next().await.is_some() {}
            result
        });
        (
            MasqueSendHalf::Parallel(ParallelSendHalf {
                sender: Some(outgoing),
                cancel: cancel.clone(),
            }),
            MasqueReceiveHalf::Parallel(receive),
            MasqueDriver::Parallel(ParallelDriver {
                task: Some(task),
                cancel,
            }),
            Some(control_updates),
        )
    }
}

type ChildExit = Option<Result<(ChildKind, Result<(), TransportError>), tokio::task::JoinError>>;

#[derive(Clone, Copy)]
enum ChildKind {
    Member(usize),
    Watch,
}

/// The manager-owned halves of one occupied slot.
struct MemberSlot {
    send: MasqueSendHalf,
    control: watch::Receiver<PeerNetworkState>,
    abort: AbortHandle,
    budget: Option<watch::Receiver<Option<H3PacketBudget>>>,
}

/// Splits one member into its slot and spawns its driver, receiver and
/// watch children. Shared by initial members and replenished ones so a
/// replacement lane is indistinguishable from an original.
#[expect(
    clippy::too_many_arguments,
    reason = "the manager's child registry, channels and cancellation are explicit at both call sites"
)]
fn spawn_member_children(
    children: &mut JoinSet<(ChildKind, Result<(), TransportError>)>,
    child_kinds: &mut HashMap<tokio::task::Id, ChildKind>,
    incoming: &mpsc::Sender<PacketBatch>,
    changed: &Arc<Notify>,
    cancel: &CancellationToken,
    index: usize,
    member: MasqueTunnel,
) -> MemberSlot {
    let budget = member.packet_budget();
    let (send, mut read, driver, control) = member.into_parts();
    let control = control.expect("CONNECT-IP member has control state");
    let abort = driver.abort_handle();
    let handle = children.spawn(async move { (ChildKind::Member(index), driver.wait().await) });
    child_kinds.insert(handle.id(), ChildKind::Member(index));
    let child_cancel = cancel.clone();
    let incoming = incoming.clone();
    let handle = children.spawn(async move {
        let result = loop {
            let batch = tokio::select! {
                biased;
                _ = child_cancel.cancelled() => break Ok(()),
                batch = read.receive_batch() => match batch {
                    Ok(batch) => batch,
                    Err(error) => break Err(error),
                },
            };
            tokio::select! {
                biased;
                _ = child_cancel.cancelled() => break Ok(()),
                result = incoming.send(batch) => {
                    if result.is_err() {
                        break Err(TransportError::TunnelClosed);
                    }
                }
            }
        };
        (ChildKind::Member(index), result)
    });
    child_kinds.insert(handle.id(), ChildKind::Member(index));
    spawn_watch_child(children, changed, cancel, Some(control.clone()));
    if let Some(budget) = &budget {
        spawn_watch_child(children, changed, cancel, Some(budget.clone()));
    }
    MemberSlot {
        send,
        control,
        abort,
        budget,
    }
}

/// Forwards watch changes to the manager's `changed` notify. The child
/// ends on pool cancellation or when the watched sender is gone.
fn spawn_watch_child<T: Clone + Send + Sync + 'static>(
    children: &mut JoinSet<(ChildKind, Result<(), TransportError>)>,
    changed: &Arc<Notify>,
    cancel: &CancellationToken,
    source: Option<watch::Receiver<T>>,
) {
    let changed = Arc::clone(changed);
    let child_cancel = cancel.clone();
    children.spawn(async move {
        let mut source = source;
        loop {
            tokio::select! {
                biased;
                _ = child_cancel.cancelled() => break,
                result = watch_change(&mut source) => {
                    if result.is_err() {
                        break;
                    }
                    changed.notify_one();
                }
            }
        }
        (ChildKind::Watch, Ok(()))
    });
}

fn mark_member_dead(
    lane: usize,
    alive: &mut [bool],
    sends: &mut [Option<MasqueSendHalf>],
    aborts: &mut [Option<AbortHandle>],
    error: &TransportError,
) {
    if !alive.get(lane).copied().unwrap_or(false) {
        return;
    }
    alive[lane] = false;
    if let Some(mut send) = sends[lane].take() {
        send.close();
    }
    if let Some(handle) = aborts[lane].take() {
        handle.abort();
    }
    tracing::warn!(
        lane,
        survivors = alive.iter().filter(|alive| **alive).count(),
        %error,
        "parallel MASQUE member lost; degrading to survivors"
    );
}

/// Records a child exit. Returns `Some` only when the pool itself must
/// stop: no survivors, an unattributable child panic, or no children.
fn note_child_exit(
    child: ChildExit,
    child_kinds: &HashMap<tokio::task::Id, ChildKind>,
    alive: &mut [bool],
    sends: &mut [Option<MasqueSendHalf>],
    aborts: &mut [Option<AbortHandle>],
    first_failure: &mut Option<TransportError>,
) -> Option<TransportError> {
    match child {
        Some(Ok((ChildKind::Member(lane), result))) => {
            let error = result.err().unwrap_or(TransportError::TunnelClosed);
            let was_alive = alive.get(lane).copied().unwrap_or(false);
            mark_member_dead(lane, alive, sends, aborts, &error);
            if was_alive && first_failure.is_none() {
                *first_failure = Some(error);
            }
            if alive.iter().any(|alive| *alive) {
                None
            } else {
                Some(first_failure.take().unwrap_or(TransportError::TunnelClosed))
            }
        }
        Some(Ok((ChildKind::Watch, _))) => None,
        Some(Err(error)) => {
            // A panicked member driver/receiver retires only its lane;
            // unattributable panics (watch tasks) still stop the pool.
            if let Some(ChildKind::Member(lane)) = child_kinds.get(&error.id()).copied() {
                let failure = TransportError::Driver(error.to_string());
                let was_alive = alive.get(lane).copied().unwrap_or(false);
                mark_member_dead(lane, alive, sends, aborts, &failure);
                if was_alive && first_failure.is_none() {
                    *first_failure = Some(failure);
                }
                if alive.iter().any(|alive| *alive) {
                    return None;
                }
                return Some(first_failure.take().unwrap_or(TransportError::TunnelClosed));
            }
            Some(TransportError::Driver(error.to_string()))
        }
        None => Some(TransportError::TunnelClosed),
    }
}

async fn watch_change<T: Clone>(source: &mut Option<watch::Receiver<T>>) -> Result<(), ()> {
    match source {
        Some(source) => source.changed().await.map_err(|_| ()),
        None => std::future::pending().await,
    }
}

/// Outcome of one pooled batch. `failures` names every lane whose send
/// failed so the manager can retire just those members. The batch itself
/// only errors when every attempted lane failed: the caller treats a
/// send error as a whole-tunnel reconnect, so one dead lane must not
/// discard the bytes healthy lanes accepted (or the pool with them).
struct SendBatchOutcome {
    result: Result<PacketBatchResult, TransportError>,
    failures: Vec<(usize, TransportError)>,
}

impl SendBatchOutcome {
    fn failed(error: TransportError) -> Self {
        Self {
            result: Err(error),
            failures: Vec::new(),
        }
    }
}

async fn send_batch(
    sends: &[Option<MasqueSendHalf>],
    router: &mut FlowRouter,
    // Routable lanes: surviving *and* adaptively active. The router's
    // dead-lane re-pin logic applies unchanged to inactive lanes.
    routable: &[bool],
    mut batch: PacketBatch,
    path: RuntimePath,
) -> SendBatchOutcome {
    // Stack arrays sized by the member cap: no per-batch Vec allocation.
    let mut lanes: [Option<PacketBatch>; MAX_LANES] = std::array::from_fn(|_| None);
    let now = Instant::now();
    while let Some(packet) = batch.pop_front() {
        if !match packet.first().map(|b| b >> 4) {
            Some(4) => path.ipv4_available,
            Some(6) => path.ipv6_available,
            _ => false,
        } {
            continue;
        }
        // One malformed packet must not fail (and retire) its whole lane
        // sub-batch; drop it here like the family filter above.
        if crate::h2::validate_ip_packet(&packet).is_err() {
            continue;
        }
        if let Some(lane) = router.lane(&packet, now, routable) {
            // A lane sub-batch is bounded by the input batch, so this
            // cannot fill in practice; dropping the packet (inner
            // protocols retransmit) still beats retiring a healthy lane.
            let _ = lanes[lane]
                .get_or_insert_with(PacketBatch::new)
                .push_back(packet);
        }
    }
    let mut result = PacketBatchResult::default();
    let mut failures: Vec<(usize, TransportError)> = Vec::new();
    let mut pending: [Option<BatchSendFuture>; MAX_LANES] = std::array::from_fn(|_| None);
    for (lane, (slot, (send, batch))) in pending.iter_mut().zip(sends.iter().zip(lanes)).enumerate()
    {
        *slot = match (send, batch) {
            (Some(send), Some(batch)) => Some(send.start_owned_batch(batch)),
            // A routable lane without a send half breaks the slot
            // invariant; report it as that lane's failure instead of
            // silently dropping its share.
            (None, Some(_)) => {
                failures.push((lane, TransportError::TunnelClosed));
                None
            }
            _ => None,
        };
    }
    let mut succeeded = false;
    poll_fn(|cx| {
        for (lane, future) in pending.iter_mut().enumerate() {
            if let Some(send) = future
                && let Poll::Ready(value) = send.as_mut().poll(cx)
            {
                match value {
                    Ok(mut value) => {
                        succeeded = true;
                        result.accepted_bytes += value.accepted_bytes;
                        result.oversized.append(&mut value.oversized);
                    }
                    // Keep polling the other lanes: returning on the
                    // first error dropped their in-flight sends too.
                    Err(error) => failures.push((lane, error)),
                }
                *future = None;
            }
        }
        if pending.iter().all(Option::is_none) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
    let result = if succeeded || failures.is_empty() {
        Ok(result)
    } else {
        Err(failures
            .first()
            .map(|(_, error)| clone_transport_error(error))
            .unwrap_or(TransportError::TunnelClosed))
    };
    SendBatchOutcome { result, failures }
}

/// Whether a lane send error proves the member is gone. Congestion
/// signals and per-packet rejections do not: the member may accept the
/// next batch, and the pool must not shrink permanently under load.
fn lane_failure_is_terminal(error: &TransportError) -> bool {
    !matches!(
        error,
        TransportError::SendTimeout
            | TransportError::SendQueueFull
            | TransportError::MalformedIpPacket
            | TransportError::Http3DatagramTooLarge { .. }
            | TransportError::InvalidVarint
    )
}

/// `TransportError` is not `Clone`; the all-lanes-failed result only
/// needs an equivalent error for the caller's reconnect decision while
/// the originals retire their lanes.
fn clone_transport_error(error: &TransportError) -> TransportError {
    match error {
        TransportError::TunnelClosed => TransportError::TunnelClosed,
        TransportError::SendTimeout => TransportError::SendTimeout,
        TransportError::SendQueueFull => TransportError::SendQueueFull,
        other => TransportError::Http3(format!("parallel member send failed: {other}")),
    }
}

struct SendRequest {
    batch: PacketBatch,
    completion: oneshot::Sender<Result<PacketBatchResult, TransportError>>,
}

pub(crate) struct ParallelSendHalf {
    sender: Option<mpsc::Sender<SendRequest>>,
    cancel: CancellationToken,
}
impl ParallelSendHalf {
    pub(crate) fn start_owned_batch(&self, batch: PacketBatch) -> BatchSendFuture {
        let sender = self.sender.clone();
        let cancel = self.cancel.clone();
        Box::pin(async move {
            let sender = sender.ok_or(TransportError::TunnelClosed)?;
            let (completion, response) = oneshot::channel();
            tokio::select! {
                biased;
                _ = cancel.cancelled() => Err(TransportError::TunnelClosed),
                result = async { sender.send(SendRequest { batch, completion }).await.map_err(|_| TransportError::TunnelClosed)?; response.await.map_err(|_| TransportError::TunnelClosed)? } => result,
            }
        })
    }
    pub(crate) fn close(&mut self) {
        self.sender.take();
        self.cancel.cancel();
    }
}

pub(crate) struct ParallelDriver {
    task: Option<JoinHandle<Result<(), TransportError>>>,
    cancel: CancellationToken,
}
impl ParallelDriver {
    pub(crate) fn abort_handle(&self) -> AbortHandle {
        self.task
            .as_ref()
            .expect("pool driver is owned")
            .abort_handle()
    }
    pub(crate) async fn wait(mut self) -> Result<(), TransportError> {
        AbortOnDropHandle::new(self.task.take().expect("pool driver is owned"))
            .await
            .map_err(|e| TransportError::Driver(e.to_string()))?
    }
}
impl Drop for ParallelDriver {
    fn drop(&mut self) {
        self.cancel.cancel();
        if let Some(task) = &self.task {
            task.abort();
        }
    }
}

#[cfg(test)]
mod tests;
