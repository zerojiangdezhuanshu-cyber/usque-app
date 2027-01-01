//! Physical-system DNS only. A question owns a single absolute deadline,
//! including time spent in a platform's socket admission queue.
//!
//! Servers are raced with the shared hedge (healthiest first, backup
//! after 250 ms, at most two candidates, one shared deadline) instead of
//! serial fair-share slicing: a silent first resolver must not spend
//! half the budget before the backup even starts. Generation/policy
//! checks and per-stage diagnostics (upstream) run inside every attempt,
//! and a network change or routing cancellation outranks other failures.
use super::{
    DNS_TIMEOUT, DirectDnsError, DirectDnsQueryContext, GeoDirectPolicy, MAX_UDP_MESSAGE,
    QueryTransport, SocketProtector, exchange_tcp, parse_query, response_is_truncated,
    validate_resolver_response, validate_response,
};
use crate::direct_diagnostics::LogLimit;
use crate::final_dns::DnsServerHealth;
use crate::socket::{LeasedIo, PhysicalSocketPurpose, connected_peer_matches};
use std::net::SocketAddr;
use std::sync::{Arc, LazyLock, Mutex};
use tokio::net::UdpSocket;
use tokio::time::{Instant, timeout_at};

#[derive(Clone, Copy, Debug)]
enum Stage {
    UdpSocket,
    UdpSend,
    UdpReceive,
    TcpSocket,
    TcpConnect,
    TcpExchange,
    Validate,
}

impl Stage {
    fn failure(self, error: DirectDnsError, index: usize, start: Instant) {
        // Bound repetition independently for each stage. A dead server must
        // not hide a subsequent failure during socket preparation.
        const STAGES: usize = Stage::Validate as usize + 1;
        static LIMITS: LazyLock<Mutex<[LogLimit; STAGES]>> =
            LazyLock::new(|| Mutex::new([LogLimit::default(); STAGES]));
        let admitted = LIMITS.lock().unwrap_or_else(|e| e.into_inner())[self as usize]
            .admit(std::time::Instant::now());
        if let Some(suppressed_count) = admitted {
            tracing::debug!(
                dns_stage = ?self, reason_code = %error, attempt = index + 1,
                elapsed_ms = start.elapsed().as_millis() as u64, suppressed_count,
                "Physical DNS attempt failed"
            );
        }
    }
}

pub(crate) async fn physical_wire_query(
    protector: &dyn SocketProtector,
    wire: &[u8],
    context: DirectDnsQueryContext,
) -> Result<Vec<u8>, DirectDnsError> {
    query(protector, wire, QueryTransport::Udp, context, None, None).await
}

pub(super) async fn query(
    protector: &dyn SocketProtector,
    wire: &[u8],
    transport: QueryTransport,
    context: DirectDnsQueryContext,
    policy: Option<&GeoDirectPolicy>,
    health: Option<&DnsServerHealth<SocketAddr>>,
) -> Result<Vec<u8>, DirectDnsError> {
    let parsed = parse_query(wire).map_err(|_| DirectDnsError::InvalidQuery)?;
    let servers = protector.physical_dns_servers();
    if servers.is_empty() {
        return Err(DirectDnsError::QueryFailed);
    }
    // The hedge wrapper reports failures as strings; keep the typed
    // error with the highest priority on the side so callers still see
    // NetworkChanged/Cancelled/Timeout exactly.
    let recorded: Arc<Mutex<Option<DirectDnsError>>> = Arc::new(Mutex::new(None));
    let server_order = Arc::new(servers.clone());
    let result = crate::final_dns::query(
        &servers,
        context.deadline,
        health,
        |server, attempt_deadline| {
            let recorded = Arc::clone(&recorded);
            let server_order = Arc::clone(&server_order);
            let parsed = &parsed;
            async move {
                let index = server_order.iter().position(|s| *s == server).unwrap_or(0);
                let start = Instant::now();
                let attempt = Attempt {
                    protector,
                    policy,
                    server,
                    context: DirectDnsQueryContext {
                        // The candidate deadline bounds the speculative
                        // first phase; a truncated UDP answer proves the
                        // server is alive, so its TCP retry runs to the
                        // overall deadline (the hedge still bounds the
                        // candidate).
                        deadline: attempt_deadline.min(context.deadline),
                        ..context
                    },
                };
                let mut stage = Stage::Validate;
                let outcome = async {
                    attempt.check()?;
                    let response = match transport {
                        QueryTransport::Udp => {
                            let udp = timeout_at(attempt.context.deadline, async {
                                let udp = attempt.udp(wire, &mut stage).await?;
                                stage = Stage::Validate;
                                validate_response(parsed, &udp)
                                    .map_err(|_| DirectDnsError::InvalidResponse)?;
                                Ok::<_, DirectDnsError>(udp)
                            })
                            .await
                            .unwrap_or(Err(DirectDnsError::Timeout))?;
                            if response_is_truncated(&udp) {
                                attempt.check()?;
                                timeout_at(context.deadline, attempt.tcp(wire, &mut stage))
                                    .await
                                    .unwrap_or(Err(DirectDnsError::Timeout))?
                            } else {
                                udp
                            }
                        }
                        QueryTransport::Tcp => {
                            timeout_at(attempt.context.deadline, attempt.tcp(wire, &mut stage))
                                .await
                                .unwrap_or(Err(DirectDnsError::Timeout))?
                        }
                    };
                    stage = Stage::Validate;
                    validate_resolver_response(wire, &response)
                        .map_err(|_| DirectDnsError::InvalidResponse)?;
                    Ok(response)
                }
                .await;
                let outcome = attempt.check_generation().and(outcome);
                match outcome {
                    Ok(response) => Ok(response),
                    Err(error) => {
                        stage.failure(error, index, start);
                        let mut slot = recorded
                            .lock()
                            .unwrap_or_else(|poisoned| poisoned.into_inner());
                        let replace = match *slot {
                            None => true,
                            Some(previous) => priority(error) > priority(previous),
                        };
                        if replace {
                            *slot = Some(error);
                        }
                        Err(error.to_string())
                    }
                }
            }
        },
    )
    .await;
    match result {
        Ok(response) => Ok(response),
        Err(_) => Err(recorded
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .unwrap_or(DirectDnsError::QueryFailed)),
    }
}

fn priority(error: DirectDnsError) -> u8 {
    match error {
        DirectDnsError::NetworkChanged | DirectDnsError::Cancelled => 3,
        DirectDnsError::Timeout => 2,
        _ => 1,
    }
}

struct Attempt<'a> {
    protector: &'a dyn SocketProtector,
    policy: Option<&'a GeoDirectPolicy>,
    server: SocketAddr,
    context: DirectDnsQueryContext,
}

impl Attempt<'_> {
    fn check_generation(&self) -> Result<(), DirectDnsError> {
        if self.protector.network_generation().unwrap_or_default()
            != self.context.network_generation
        {
            return Err(DirectDnsError::NetworkChanged);
        }
        if self
            .policy
            .is_some_and(|p| !p.routing_is_current(p.routing_revision()))
        {
            return Err(DirectDnsError::Cancelled);
        }
        Ok(())
    }

    fn check(&self) -> Result<(), DirectDnsError> {
        self.check_generation()?;
        if Instant::now() >= self.context.deadline {
            return Err(DirectDnsError::Timeout);
        }
        Ok(())
    }

    async fn udp(&self, wire: &[u8], stage: &mut Stage) -> Result<Vec<u8>, DirectDnsError> {
        *stage = Stage::UdpSocket;
        let (socket, _lease) = self
            .protector
            .prepare_udp(
                self.server,
                PhysicalSocketPurpose::Direct,
                self.context.network_generation,
            )
            .await
            .map_err(|_| DirectDnsError::SocketProtectFailed)?;
        let socket =
            UdpSocket::from_std(socket).map_err(|_| DirectDnsError::SocketProtectFailed)?;
        self.check()?;
        // Connect like the preset DNS path: the kernel then filters
        // replies to this server and delivers ICMP port-unreachable
        // immediately, so a dead resolver fails fast instead of burning
        // the attempt window. Agent-owned sockets may already be
        // connected to the exact peer (and Darwin rejects sendto on a
        // connected socket, hence send() below).
        match socket.peer_addr() {
            Ok(peer) if connected_peer_matches(peer, self.server) => {}
            Ok(_) => return Err(DirectDnsError::SocketProtectFailed),
            Err(_) => socket
                .connect(self.server)
                .await
                .map_err(|_| DirectDnsError::QueryFailed)?,
        }
        *stage = Stage::UdpSend;
        let sent = socket
            .send(wire)
            .await
            .map_err(|_| DirectDnsError::QueryFailed)?;
        if sent != wire.len() {
            return Err(DirectDnsError::QueryFailed);
        }
        *stage = Stage::UdpReceive;
        // A stray/mismatched datagram (late answer to an earlier query
        // on a reused ephemeral port, spoof attempt) must not fail the
        // attempt: keep receiving until the matching answer. The
        // caller's timeout bounds the loop.
        let parsed = parse_query(wire).ok();
        loop {
            let mut response = vec![0; MAX_UDP_MESSAGE];
            let (n, peer) = socket
                .recv_from(&mut response)
                .await
                .map_err(|_| DirectDnsError::QueryFailed)?;
            if !connected_peer_matches(peer, self.server) {
                continue;
            }
            response.truncate(n);
            if let Some(parsed) = &parsed
                && validate_response(parsed, &response).is_err()
            {
                continue;
            }
            return Ok(response);
        }
    }

    async fn tcp(&self, wire: &[u8], stage: &mut Stage) -> Result<Vec<u8>, DirectDnsError> {
        *stage = Stage::TcpSocket;
        let (socket, lease) = self
            .protector
            .prepare_tcp(
                self.server,
                PhysicalSocketPurpose::Direct,
                self.context.network_generation,
            )
            .await
            .map_err(|_| DirectDnsError::SocketProtectFailed)?;
        self.check()?;
        *stage = Stage::TcpConnect;
        let stream = socket
            .connect(self.server)
            .await
            .map_err(|_| DirectDnsError::ConnectFailed)?;
        self.check()?;
        *stage = Stage::TcpExchange;
        exchange_tcp(LeasedIo::new(stream, lease), wire)
            .await
            .map_err(|_| DirectDnsError::QueryFailed)
    }
}

/// An application-chosen UDP destination is a single exchange, not a resolver pool.
pub(crate) async fn direct_udp(
    protector: &dyn SocketProtector,
    server: SocketAddr,
    wire: &[u8],
) -> Result<Vec<u8>, String> {
    let context = DirectDnsQueryContext {
        network_generation: protector.network_generation().unwrap_or_default(),
        deadline: Instant::now() + DNS_TIMEOUT,
    };
    let attempt = Attempt {
        protector,
        policy: None,
        server,
        context,
    };
    timeout_at(context.deadline, attempt.udp(wire, &mut Stage::UdpSocket))
        .await
        .unwrap_or(Err(DirectDnsError::Timeout))
        .map_err(|error| error.to_string())
}
