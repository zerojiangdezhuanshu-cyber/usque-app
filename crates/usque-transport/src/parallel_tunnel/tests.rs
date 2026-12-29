use super::*;
use bytes::Bytes;

fn packet(port: u16) -> Vec<u8> {
    let mut packet = vec![0; 40];
    packet[0] = 0x45;
    packet[2..4].copy_from_slice(&40u16.to_be_bytes());
    packet[8] = 64;
    packet[9] = 6;
    packet[12..16].copy_from_slice(&[172, 16, 0, 2]);
    packet[16..20].copy_from_slice(&[192, 0, 2, 1]);
    packet[20..22].copy_from_slice(&port.to_be_bytes());
    packet[22..24].copy_from_slice(&443u16.to_be_bytes());
    packet[32] = 0x50;
    packet
}

#[test]
fn flows_are_pinned_and_use_every_requested_connection() {
    for count in 2..=6 {
        let mut router = FlowRouter::new(count);
        let now = Instant::now();
        let mut used = std::collections::HashSet::new();
        for port in 49152..49408 {
            let mut first = packet(port);
            let alive = vec![true; count];
            let lane = router.lane(&first, now, &alive).unwrap();
            first[25] = 7; // TCP sequence changes, not the flow.
            first[33] = 0x11;
            assert_eq!(router.lane(&first, now, &alive), Some(lane));
            used.insert(lane);
        }
        assert_eq!(used.len(), count);
    }
}

#[test]
fn fragments_follow_the_first_fragment_and_expire_without_reassignment() {
    let now = Instant::now();
    let mut router = FlowRouter::new(6);
    let mut first = packet(50000);
    first[4..6].copy_from_slice(&123u16.to_be_bytes());
    first[6..8].copy_from_slice(&0x2000u16.to_be_bytes());
    let mut tail = first.clone();
    tail[6..8].copy_from_slice(&1u16.to_be_bytes());
    tail[20..].fill(0);
    assert_eq!(router.lane(&tail, now, &[true; 6]), None);
    let lane = router.lane(&first, now, &[true; 6]).unwrap();
    assert_eq!(router.lane(&tail, now, &[true; 6]), Some(lane));
    assert_eq!(router.lane(&tail, now + FRAGMENT_IDLE, &[true; 6]), None);
}

#[test]
fn ipv6_udp_fragments_keep_the_same_connection() {
    let mut first = vec![0; 56];
    first[0] = 0x60;
    first[4..6].copy_from_slice(&16u16.to_be_bytes());
    first[6] = 44;
    first[8..24].copy_from_slice(&"2001:db8::2".parse::<Ipv6Addr>().unwrap().octets());
    first[24..40].copy_from_slice(&"2001:db8::3".parse::<Ipv6Addr>().unwrap().octets());
    first[40] = 17;
    first[43] = 1;
    first[44..48].copy_from_slice(&1234u32.to_be_bytes());
    first[48..50].copy_from_slice(&50000u16.to_be_bytes());
    first[50..52].copy_from_slice(&53u16.to_be_bytes());
    let mut tail = first.clone();
    tail[42..44].copy_from_slice(&8u16.to_be_bytes());
    tail[48..].fill(0);
    let mut router = FlowRouter::new(6);
    let now = Instant::now();
    assert_eq!(router.lane(&tail, now, &[true; 6]), None);
    let lane = router.lane(&first, now, &[true; 6]).unwrap();
    assert_eq!(router.lane(&tail, now, &[true; 6]), Some(lane));
    tail[47] ^= 1;
    assert_eq!(router.lane(&tail, now, &[true; 6]), None);
}

#[test]
fn fragment_admission_has_a_hard_bound() {
    let now = Instant::now();
    let mut router = FlowRouter::new(2);
    for id in 0..FRAGMENTS {
        let mut value = packet(50000);
        value[4..6].copy_from_slice(&(id as u16).to_be_bytes());
        value[6..8].copy_from_slice(&0x2000u16.to_be_bytes());
        assert!(router.lane(&value, now, &[true; 2]).is_some());
    }
    let mut rejected = packet(50000);
    rejected[4..6].copy_from_slice(&(FRAGMENTS as u16).to_be_bytes());
    rejected[6..8].copy_from_slice(&0x2000u16.to_be_bytes());
    assert_eq!(router.lane(&rejected, now, &[true; 2]), None);
    assert_eq!(router.fragments.len(), FRAGMENTS);
    assert!(
        router
            .lane(&rejected, now + FRAGMENT_IDLE, &[true; 2])
            .is_some()
    );
}

#[test]
fn control_and_packet_budget_are_conservative_across_all_members() {
    let addresses = (Ipv4Addr::new(172, 16, 0, 2), "2001:db8::2".parse().unwrap());
    let restricted = PeerNetworkState {
        assignments_advertised: true,
        assigned_addresses: vec![IpPrefix {
            request_id: 0,
            address: IpAddr::V4(addresses.0),
            prefix_len: 32,
        }],
        ..Default::default()
    };
    let states = [PeerNetworkState::default(), restricted];
    let path = allowed_families(
        states.iter(),
        Transport::Http3,
        AddressFamily::Ipv4,
        addresses,
    );
    assert!(path.ipv4_available);
    assert!(!path.ipv6_available);
    let merged = control_for(path, addresses);
    let path = apply_peer_network_state(
        RuntimePath {
            ipv6_available: true,
            ..path
        },
        &merged,
        addresses.0,
        addresses.1,
    );
    assert!(!path.ipv6_available);
    let (first, a) = watch::channel(Some(H3PacketBudget {
        limit: 1400,
        confirmed: true,
    }));
    let (_, b) = watch::channel(Some(H3PacketBudget {
        limit: 1200,
        confirmed: false,
    }));
    assert_eq!(
        minimum_budget([&a, &b]),
        Some(H3PacketBudget {
            limit: 1200,
            confirmed: false
        })
    );
    first.send_replace(None);
    assert_eq!(
        minimum_budget([&a]),
        Some(H3PacketBudget {
            limit: 128,
            confirmed: false
        })
    );
}

#[tokio::test]
async fn real_tunnel_halves_preserve_affinity_merge_receive_and_stop_every_member() {
    use crate::h3::regression_tests::scripted_tunnel;
    let (first, mut first_peer) = scripted_tunnel();
    let (second, mut second_peer) = scripted_tunnel();
    let members = vec![
        MasqueTunnel::Http3(Box::new(first)),
        MasqueTunnel::Http3(Box::new(second)),
    ];
    let pool = ParallelTunnel::new(
        members,
        AddressFamily::Ipv4,
        (Ipv4Addr::new(172, 16, 0, 2), "2001:db8::2".parse().unwrap()),
    );
    let (mut send, mut receive, driver, _) = pool.into_parts();
    let mut batch = PacketBatch::new();
    for port in 50000..50016 {
        batch.push_back(Bytes::from(packet(port))).unwrap();
    }
    let sending = send.start_owned_batch(batch);
    let sender = tokio::spawn(sending);
    let mut counts = [0; 2];
    for _ in 0..20 {
        tokio::task::yield_now().await;
        for (index, peer) in [&mut first_peer, &mut second_peer].into_iter().enumerate() {
            if let Some((batch, completion)) = peer.take_outgoing() {
                counts[index] += batch.len();
                let accepted_bytes = batch.bytes();
                completion
                    .send(PacketBatchResult {
                        accepted_bytes,
                        oversized: Vec::new(),
                    })
                    .unwrap();
            }
        }
        if counts.iter().sum::<usize>() == 16 {
            break;
        }
    }
    assert!(counts.iter().all(|n| *n > 0));
    assert_eq!(sender.await.unwrap().unwrap().accepted_bytes, 16 * 40);
    first_peer
        .incoming
        .send(PacketBatch::single(Bytes::from(packet(51000))))
        .await
        .unwrap();
    second_peer
        .incoming
        .send(PacketBatch::single(Bytes::from(packet(52000))))
        .await
        .unwrap();
    assert_eq!(receive.receive_batch().await.unwrap().len(), 1);
    assert_eq!(receive.receive_batch().await.unwrap().len(), 1);
    send.close();
    tokio::time::timeout(Duration::from_secs(2), driver.wait())
        .await
        .unwrap()
        .unwrap();
    assert!(first_peer.incoming.is_closed());
    assert!(second_peer.incoming.is_closed());
    assert!(
        send.start_owned_batch(PacketBatch::single(Bytes::from(packet(53000))))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn one_failed_member_degrades_the_pool_and_last_failure_stops_it() {
    let mut members = Vec::new();
    let mut peers = Vec::new();
    for _ in 0..6 {
        let (tunnel, peer) = crate::h3::regression_tests::scripted_tunnel();
        members.push(MasqueTunnel::Http3(Box::new(tunnel)));
        peers.push(peer);
    }
    let pool = MasqueTunnel::Parallel(Box::new(ParallelTunnel::new(
        members,
        AddressFamily::Ipv4,
        (Ipv4Addr::new(172, 16, 0, 2), "2001:db8::2".parse().unwrap()),
    )));
    assert!(pool.migration_handle().is_none());
    assert!(crate::endpoint_race::RaceConnection::is_alive(&pool));
    let (send, mut receive, driver, _) = pool.into_parts();
    let mut driver = tokio::spawn(driver.wait());
    // One member dies: the pool must keep serving on the other five
    // instead of tearing down a working tunnel.
    drop(peers.pop());
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(50), &mut driver)
            .await
            .is_err(),
        "driver must survive one member failure"
    );
    let mut batch = PacketBatch::new();
    for port in 50000..50016 {
        batch.push_back(Bytes::from(packet(port))).unwrap();
    }
    let sender = tokio::spawn(send.start_owned_batch(batch));
    let mut accepted = 0;
    for _ in 0..50 {
        tokio::task::yield_now().await;
        for peer in &mut peers {
            if let Some((batch, completion)) = peer.take_outgoing() {
                accepted += batch.len();
                let accepted_bytes = batch.bytes();
                completion
                    .send(PacketBatchResult {
                        accepted_bytes,
                        oversized: Vec::new(),
                    })
                    .unwrap();
            }
        }
        if accepted == 16 {
            break;
        }
    }
    assert_eq!(accepted, 16);
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), sender)
            .await
            .unwrap()
            .unwrap()
            .unwrap()
            .accepted_bytes,
        16 * 40
    );
    // Losing every remaining member stops the pool for supervisor recovery.
    drop(peers);
    assert!(
        tokio::time::timeout(Duration::from_secs(2), driver)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
    assert!(receive.receive_batch().await.is_err());
}

#[test]
fn dead_lane_flows_repin_but_survivor_flows_do_not_move() {
    let now = Instant::now();
    let mut router = FlowRouter::new(4);
    let all_alive = [true; 4];
    let mut lanes = Vec::new();
    for port in 49152..49216 {
        lanes.push(router.lane(&packet(port), now, &all_alive).unwrap());
    }
    let dead = lanes[0];
    let mut alive = all_alive;
    alive[dead] = false;
    for (port, lane) in (49152..49216).zip(lanes) {
        let next = router.lane(&packet(port), now, &alive).unwrap();
        assert_ne!(next, dead);
        if lane != dead {
            assert_eq!(next, lane, "survivor flow moved");
        }
    }
    assert_eq!(router.lane(&packet(50000), now, &[false; 4]), None);
}

#[tokio::test]
async fn lane_death_mid_batch_keeps_survivor_bytes_and_the_pool() {
    use crate::h3::regression_tests::scripted_tunnel;
    let (first, mut first_peer) = scripted_tunnel();
    let (second, mut second_peer) = scripted_tunnel();
    let pool = ParallelTunnel::new(
        vec![
            MasqueTunnel::Http3(Box::new(first)),
            MasqueTunnel::Http3(Box::new(second)),
        ],
        AddressFamily::Ipv4,
        (Ipv4Addr::new(172, 16, 0, 2), "2001:db8::2".parse().unwrap()),
    );
    let (send, _receive, driver, _) = pool.into_parts();
    let mut driver = tokio::spawn(driver.wait());
    let mut batch = PacketBatch::new();
    for port in 50000..50016 {
        batch.push_back(Bytes::from(packet(port))).unwrap();
    }
    let sender = tokio::spawn(send.start_owned_batch(batch));
    // Wait until both lanes hold their share, then kill the first member
    // without completing its send: its completion channel closes, which
    // the lane observes as TunnelClosed.
    let mut shares = [None, None];
    for _ in 0..50 {
        tokio::task::yield_now().await;
        if shares[0].is_none() {
            shares[0] = first_peer.take_outgoing();
        }
        if shares[1].is_none() {
            shares[1] = second_peer.take_outgoing();
        }
        if shares.iter().all(Option::is_some) {
            break;
        }
    }
    let (dead_share, dead_completion) = shares[0].take().expect("first lane share");
    let (live_share, live_completion) = shares[1].take().expect("second lane share");
    assert!(!dead_share.is_empty() && !live_share.is_empty());
    let live_bytes = live_share.bytes();
    drop(dead_completion);
    drop(first_peer);
    live_completion
        .send(PacketBatchResult {
            accepted_bytes: live_bytes,
            oversized: Vec::new(),
        })
        .unwrap();
    // Partial success is Ok: an Err here would make the caller reconnect
    // the whole tunnel even though a survivor accepted its share.
    let result = tokio::time::timeout(Duration::from_secs(2), sender)
        .await
        .unwrap()
        .unwrap()
        .expect("survivor share must keep the batch Ok");
    assert_eq!(result.accepted_bytes, live_bytes);
    assert!(
        tokio::time::timeout(Duration::from_millis(50), &mut driver)
            .await
            .is_err(),
        "driver must survive one member failure"
    );
    // The next batch routes only to the survivor.
    let mut batch = PacketBatch::new();
    for port in 51000..51016 {
        batch.push_back(Bytes::from(packet(port))).unwrap();
    }
    let sender = tokio::spawn(send.start_owned_batch(batch));
    let mut accepted = 0;
    for _ in 0..50 {
        tokio::task::yield_now().await;
        if let Some((batch, completion)) = second_peer.take_outgoing() {
            accepted += batch.len();
            let accepted_bytes = batch.bytes();
            completion
                .send(PacketBatchResult {
                    accepted_bytes,
                    oversized: Vec::new(),
                })
                .unwrap();
        }
        if accepted == 16 {
            break;
        }
    }
    assert_eq!(accepted, 16);
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), sender)
            .await
            .unwrap()
            .unwrap()
            .unwrap()
            .accepted_bytes,
        16 * 40
    );
    drop(second_peer);
    assert!(
        tokio::time::timeout(Duration::from_secs(2), driver)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
}

#[test]
fn congestion_and_bad_packets_do_not_retire_a_lane() {
    for error in [
        TransportError::SendTimeout,
        TransportError::SendQueueFull,
        TransportError::MalformedIpPacket,
        TransportError::Http3DatagramTooLarge {
            maximum_packet_size: 1200,
        },
    ] {
        assert!(!lane_failure_is_terminal(&error), "{error}");
    }
    for error in [
        TransportError::TunnelClosed,
        TransportError::H2LivenessTimeout,
        TransportError::Driver("gone".into()),
    ] {
        assert!(lane_failure_is_terminal(&error), "{error}");
    }
}

#[test]
fn lane_scaler_starts_at_two_and_scales_up_with_load_to_the_ceiling() {
    let t0 = Instant::now();
    let mut scaler = LaneScaler::new(t0);
    assert_eq!(scaler.active, 2);
    // Light load (0.4 MB/s) keeps the floor.
    scaler.observe(100_000, 100, 8, t0 + Duration::from_millis(250));
    assert_eq!(scaler.active, 2);
    // 10 MB/s offered = 4 lane-equivalents at the per-lane target.
    scaler.observe(2_500_000, 1_000, 8, t0 + Duration::from_millis(500));
    assert_eq!(scaler.active, 4);
    // Packet rate alone (download ACKs) can open lanes: 12k pkt/s.
    scaler.observe(100_000, 3_000, 8, t0 + Duration::from_millis(750));
    assert_eq!(scaler.active, 8);
    // Never above the surviving/configured ceiling.
    scaler.observe(100_000_000, 100_000, 5, t0 + Duration::from_millis(1_000));
    assert_eq!(scaler.active, 5);
}

#[test]
fn lane_scaler_scales_down_slowly_only_under_sustained_low_load() {
    let t0 = Instant::now();
    let mut scaler = LaneScaler::new(t0);
    scaler.observe(5_000_000, 4_000, 8, t0 + Duration::from_millis(250));
    assert_eq!(scaler.active, 8);
    // Low windows for under the sustain period retire nothing.
    let mut now = t0 + Duration::from_millis(250);
    for _ in 0..12 {
        now += Duration::from_millis(250);
        scaler.observe(10_000, 10, 8, now);
    }
    assert_eq!(scaler.active, 8);
    // Crossing the sustain period retires exactly one lane.
    now += Duration::from_millis(250);
    scaler.observe(10_000, 10, 8, now);
    assert_eq!(scaler.active, 7);
}

#[test]
fn lane_scaler_idle_gap_does_not_scale_down_and_mask_skips_dead_lanes() {
    let t0 = Instant::now();
    let mut scaler = LaneScaler::new(t0);
    scaler.observe(2_500_000, 1_000, 8, t0 + Duration::from_millis(250));
    assert_eq!(scaler.active, 4);
    // A burst after a long idle gap is judged on its own window, not
    // averaged over the idle time into a scale-down.
    scaler.observe(10_000, 10, 8, t0 + Duration::from_secs(30));
    assert_eq!(scaler.active, 4);
    // Routable = first `active` survivors; dead lanes never route.
    let alive = [false, true, true, false, true, true, true, true];
    let mask = scaler.routable(&alive);
    assert_eq!(
        &mask[..8],
        &[false, true, true, false, true, true, false, false]
    );
    // A two-member pool is unchanged by adaptation.
    let mut pair = LaneScaler::new(t0);
    pair.observe(100_000_000, 100_000, 2, t0 + Duration::from_millis(250));
    assert_eq!(pair.active, 2);
}

type ScriptedPeers = Arc<std::sync::Mutex<Vec<crate::h3::regression_tests::ScriptedTunnelPeer>>>;

fn scripted_replenisher(
    peers: ScriptedPeers,
    dials: Arc<std::sync::atomic::AtomicUsize>,
    failures_before_success: usize,
) -> LaneReplenisher {
    Arc::new(move |_cancellation| {
        let peers = Arc::clone(&peers);
        let dials = Arc::clone(&dials);
        Box::pin(async move {
            let attempt = dials.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if attempt < failures_before_success {
                return Err(TransportError::Http3("scripted dial failure".into()));
            }
            let (tunnel, peer) = crate::h3::regression_tests::scripted_tunnel();
            peers.lock().unwrap().push(peer);
            Ok(MasqueTunnel::Http3(Box::new(tunnel)))
        })
    })
}

fn scripted_pool(
    count: usize,
) -> (
    Vec<MasqueTunnel>,
    Vec<crate::h3::regression_tests::ScriptedTunnelPeer>,
) {
    let mut members = Vec::new();
    let mut peers = Vec::new();
    for _ in 0..count {
        let (tunnel, peer) = crate::h3::regression_tests::scripted_tunnel();
        members.push(MasqueTunnel::Http3(Box::new(tunnel)));
        peers.push(peer);
    }
    (members, peers)
}

fn pool_addresses() -> (Ipv4Addr, Ipv6Addr) {
    (Ipv4Addr::new(172, 16, 0, 2), "2001:db8::2".parse().unwrap())
}

#[tokio::test]
async fn dead_lane_is_replenished_and_routes_again() {
    let (members, mut peers) = scripted_pool(2);
    let replacements: ScriptedPeers = Arc::default();
    let dials = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let pool = ParallelTunnel::new(members, AddressFamily::Ipv4, pool_addresses())
        .with_replenisher(
            2,
            scripted_replenisher(Arc::clone(&replacements), Arc::clone(&dials), 0),
        );
    let (mut send, _receive, driver, _) = pool.into_parts();
    // Kill lane 1; the pool degrades to one lane, then the manager
    // redials the slot instead of staying shrunk for the connection's
    // whole life.
    drop(peers.pop());
    tokio::time::sleep(Duration::from_millis(1_600)).await;
    assert_eq!(dials.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(replacements.lock().unwrap().len(), 1);
    // The replacement lane takes its share of new batches.
    let mut batch = PacketBatch::new();
    for port in 50000..50016 {
        batch.push_back(Bytes::from(packet(port))).unwrap();
    }
    let sender = tokio::spawn(send.start_owned_batch(batch));
    let mut counts = [0usize; 2];
    for _ in 0..100 {
        tokio::task::yield_now().await;
        if let Some((batch, completion)) = peers[0].take_outgoing() {
            counts[0] += batch.len();
            completion
                .send(PacketBatchResult {
                    accepted_bytes: batch.bytes(),
                    oversized: Vec::new(),
                })
                .unwrap();
        }
        let mut replacements = replacements.lock().unwrap();
        if let Some((batch, completion)) = replacements[0].take_outgoing() {
            counts[1] += batch.len();
            completion
                .send(PacketBatchResult {
                    accepted_bytes: batch.bytes(),
                    oversized: Vec::new(),
                })
                .unwrap();
        }
        drop(replacements);
        if counts.iter().sum::<usize>() == 16 {
            break;
        }
    }
    assert!(counts.iter().all(|n| *n > 0), "counts {counts:?}");
    assert_eq!(sender.await.unwrap().unwrap().accepted_bytes, 16 * 40);
    send.close();
    tokio::time::timeout(Duration::from_secs(2), driver.wait())
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn degraded_start_replenishes_up_to_the_configured_width() {
    let (members, _peers) = scripted_pool(2);
    let replacements: ScriptedPeers = Arc::default();
    let dials = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    // Configured for four, started with two: the missing lanes are
    // dialed in the background, one at a time with a stagger.
    let pool = ParallelTunnel::new(members, AddressFamily::Ipv4, pool_addresses())
        .with_replenisher(
            4,
            scripted_replenisher(Arc::clone(&replacements), Arc::clone(&dials), 0),
        );
    let (mut send, mut receive, driver, _) = pool.into_parts();
    tokio::time::sleep(Duration::from_millis(2_000)).await;
    assert_eq!(dials.load(std::sync::atomic::Ordering::SeqCst), 2);
    assert_eq!(replacements.lock().unwrap().len(), 2);
    // A replenished lane's receive path is merged like an original's.
    let incoming = replacements.lock().unwrap()[1].incoming.clone();
    incoming
        .send(PacketBatch::single(Bytes::from(packet(51000))))
        .await
        .unwrap();
    assert_eq!(receive.receive_batch().await.unwrap().len(), 1);
    send.close();
    tokio::time::timeout(Duration::from_secs(2), driver.wait())
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn replenishment_retries_transient_failures_but_stops_on_terminal_ones() {
    // Transient dial failure: backoff, then success.
    let (members, mut peers) = scripted_pool(2);
    let replacements: ScriptedPeers = Arc::default();
    let dials = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let pool = ParallelTunnel::new(members, AddressFamily::Ipv4, pool_addresses())
        .with_replenisher(
            2,
            scripted_replenisher(Arc::clone(&replacements), Arc::clone(&dials), 1),
        );
    let (mut send, _receive, driver, _) = pool.into_parts();
    drop(peers.pop());
    tokio::time::sleep(Duration::from_millis(2_800)).await;
    assert_eq!(dials.load(std::sync::atomic::Ordering::SeqCst), 2);
    assert_eq!(replacements.lock().unwrap().len(), 1);
    send.close();
    tokio::time::timeout(Duration::from_secs(2), driver.wait())
        .await
        .unwrap()
        .unwrap();

    // Pin mismatch: replenishment disables itself instead of redialing
    // a failure only the supervisor's pin refresh can fix.
    let (members, mut peers) = scripted_pool(2);
    let dials = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let terminal_dials = Arc::clone(&dials);
    let replenisher: LaneReplenisher = Arc::new(move |_cancellation| {
        let dials = Arc::clone(&terminal_dials);
        Box::pin(async move {
            dials.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Err(TransportError::EndpointPinMismatch)
        })
    });
    let pool = ParallelTunnel::new(members, AddressFamily::Ipv4, pool_addresses())
        .with_replenisher(2, replenisher);
    let (mut send, _receive, driver, _) = pool.into_parts();
    drop(peers.pop());
    tokio::time::sleep(Duration::from_millis(2_800)).await;
    assert_eq!(dials.load(std::sync::atomic::Ordering::SeqCst), 1);
    send.close();
    tokio::time::timeout(Duration::from_secs(2), driver.wait())
        .await
        .unwrap()
        .unwrap();
}
