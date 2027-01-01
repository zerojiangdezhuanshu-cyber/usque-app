use alloc::vec;
use core::net::SocketAddr;

use bytes::Bytes;
use smoltcp::{iface::SocketHandle, socket::udp, wire::IpVersion};

use crate::{
    netcore,
    netcore::command::{
        Error, Response,
        udp::{Command as UdpCommand, READY_LIMIT, Response as UdpResponse, SEND_BYTES},
    },
};

/// One live UDP socket's reservation against the aggregate buffer budget.
#[derive(Debug, Clone, Copy)]
pub(crate) struct UdpBufferAllocation {
    bytes: usize,
    preferred: bool,
}

/// Current bounded UDP buffer usage.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct UdpBufferUsage {
    preferred_bytes: usize,
    total_bytes: usize,
    preferred_sockets: usize,
    fallback_sockets: usize,
    rejected_sockets: usize,
}

impl netcore::Netstack {
    /// Process a UDP socket command.
    #[tracing::instrument(skip_all, fields(?handle, ?cmd), level = "debug")]
    pub(crate) fn process_udp(
        &mut self,
        cmd: UdpCommand,
        handle: Option<SocketHandle>,
    ) -> Response {
        let receive_override = match &cmd {
            UdpCommand::BindWithReceiveBuffer {
                receive_buffer_size,
                receive_message_count,
                ..
            } => Some((*receive_buffer_size, *receive_message_count)),
            _ => None,
        };
        match cmd {
            UdpCommand::Bind { endpoint } | UdpCommand::BindWithReceiveBuffer { endpoint, .. } => {
                if endpoint.port() == 0 {
                    tracing::error!(?endpoint, "udp bind: zero port");
                    return Response::Error(Error::unaddressable());
                }
                if let Some((bytes, packets)) = receive_override
                    && (bytes == 0 || bytes > 128 * 1024 || packets == 0 || packets > 512)
                {
                    return Response::Error(Error::big_packet());
                }
                let (receive, transmit, allocation) =
                    match self.allocate_udp_buffers(receive_override) {
                        Ok(buffers) => buffers,
                        Err(error) => return Response::Error(error),
                    };
                let mut sock = udp::Socket::new(receive, transmit);

                // The two possible failure cases for `bind` are that the port is zero or the socket
                // was already open. Those are handled, so failure is impossible here.
                sock.bind(endpoint).unwrap();

                let handle = self.socket_set.add(sock);
                if let Some(allocation) = allocation {
                    self.udp_buffer_allocations.push((handle, allocation));
                }

                UdpResponse::Bound {
                    local: endpoint,
                    handle,
                }
                .into()
            }
            UdpCommand::Send { endpoint, buf } => {
                let handle = handle.unwrap();

                let sock = self.socket_set.get_mut::<udp::Socket>(handle);
                let sock_is_v4 = sock
                    .endpoint()
                    .addr
                    .is_some_and(|ep| ep.version() == IpVersion::Ipv4);

                if endpoint.is_ipv4() != sock_is_v4 {
                    return Response::Error(Error::wrong_ip_version());
                }

                if buf.len() > sock.payload_send_capacity() {
                    tracing::error!(
                        len = buf.len(),
                        socket_capacity = sock.payload_send_capacity(),
                        "requested message size overflows socket capacity",
                    );

                    return Response::Error(Error::big_packet());
                }

                match sock.send_slice(&buf, endpoint) {
                    Ok(_n) => Response::Ok,
                    // This means that the _current_ buffer is too full, but since we checked if we
                    // had send capacity, it should be available in the future, so just punt and
                    // wouldblock until then.
                    Err(udp::SendError::BufferFull) => Response::WouldBlock {
                        command: UdpCommand::Send { buf, endpoint }.into(),
                        handle: Some(handle),
                    },
                    Err(udp::SendError::Unaddressable) => {
                        tracing::error!(?endpoint, "invalid endpoint");
                        Response::Error(Error::unaddressable())
                    }
                }
            }
            UdpCommand::Recv { max_len } => {
                let sock = self
                    .socket_set
                    .get_mut::<udp::Socket>(unwrap_handle!(handle));

                match sock.recv() {
                    Ok((b, meta)) => {
                        let mut len = b.len();
                        let mut truncated = None;

                        if let Some(max_len) = max_len {
                            let max_len = max_len.get();

                            if len > max_len {
                                truncated = Some(len);
                                tracing::warn!(len, max_len, "udp read truncated");
                            }

                            len = max_len.min(len);
                        }

                        UdpResponse::RecvFrom {
                            remote: SocketAddr::new(meta.endpoint.addr.into(), meta.endpoint.port),
                            buf: Bytes::copy_from_slice(&b[..len]),
                            truncated,
                        }
                        .into()
                    }
                    Err(udp::RecvError::Exhausted) => Response::WouldBlock {
                        command: UdpCommand::Recv { max_len }.into(),
                        handle,
                    },
                    Err(udp::RecvError::Truncated) => {
                        // this can't occur for recv() as we have a view into the backing
                        // socketbuffer storage. truncated only occurs for recv_slice().
                        unreachable!()
                    }
                }
            }
            UdpCommand::SendReady {
                endpoint,
                mut packets,
            } => {
                let id = unwrap_handle!(handle);
                let sock = self.socket_set.get_mut::<udp::Socket>(id);
                let ipv4 = sock
                    .endpoint()
                    .addr
                    .is_some_and(|ep| ep.version() == IpVersion::Ipv4);
                if endpoint.is_ipv4() != ipv4 {
                    return Response::Error(Error::wrong_ip_version());
                }
                if packets.is_empty()
                    || packets.len() > READY_LIMIT
                    || packets
                        .iter()
                        .any(|p| p.len() > SEND_BYTES || p.len() > sock.payload_send_capacity())
                    || packets.iter().map(|p| p.len()).sum::<usize>() > SEND_BYTES
                {
                    return Response::Error(Error::big_packet());
                }
                let mut accepted = 0;
                for p in &packets {
                    match sock.send_slice(p, endpoint) {
                        Ok(()) => accepted += 1,
                        Err(udp::SendError::BufferFull) => break,
                        Err(udp::SendError::Unaddressable) => {
                            return Response::Error(Error::unaddressable());
                        }
                    }
                }
                if accepted > 0 {
                    packets.drain(..accepted);
                    UdpResponse::Unsent(packets).into()
                } else {
                    Response::WouldBlock {
                        handle,
                        command: UdpCommand::SendReady { endpoint, packets }.into(),
                    }
                }
            }
            UdpCommand::RecvReady => {
                let sock = self
                    .socket_set
                    .get_mut::<udp::Socket>(unwrap_handle!(handle));
                let mut read = || {
                    let (bytes, meta) = sock.recv().ok()?;
                    let addr = SocketAddr::new(meta.endpoint.addr.into(), meta.endpoint.port);
                    Some((addr, Bytes::copy_from_slice(bytes)))
                };
                let Some(first) = read() else {
                    return Response::WouldBlock {
                        handle,
                        command: UdpCommand::RecvReady.into(),
                    };
                };
                let rest = core::iter::from_fn(read).take(READY_LIMIT - 1).collect();
                UdpResponse::Received(first, rest).into()
            }
            UdpCommand::Close => {
                // NOTE(npry): smoltcp supports socket reuse via `socket.close()`, which puts the
                // socket in a valid state to re-bound. We don't support that for API simplicity,
                // but we could in principle if there was a motivating reason.
                // Cancelled-creation reclaim also arrives here, so releasing
                // the budget reservation here covers both paths.
                let handle = unwrap_handle!(handle);
                self.release_udp_buffer_allocation(handle);
                self.socket_set.remove(handle);

                Response::Ok
            }
        }
    }

    fn udp_packet_buffer(tier: (usize, usize)) -> udp::PacketBuffer<'static> {
        udp::PacketBuffer::new(vec![udp::PacketMetadata::EMPTY; tier.1], vec![0; tier.0])
    }

    /// Allocate a new UDP socket's receive/transmit buffers.
    ///
    /// Without a policy this is the legacy behavior: the configured sizes
    /// (or the caller's receive override) with no aggregate bound. With a
    /// policy, sockets take the preferred tier while its budget allows,
    /// then the fallback tier, and are rejected only when even a fallback
    /// socket exceeds the total budget. A receive override fixes the
    /// receive tier; only the transmit side downshifts.
    fn allocate_udp_buffers(
        &mut self,
        receive_override: Option<(usize, usize)>,
    ) -> Result<
        (
            udp::PacketBuffer<'static>,
            udp::PacketBuffer<'static>,
            Option<UdpBufferAllocation>,
        ),
        Error,
    > {
        let preferred = (self.config.udp_buffer_size, self.config.udp_message_count);
        let Some(policy) = self.config.udp_buffer_policy else {
            let receive = receive_override.unwrap_or(preferred);
            return Ok((
                Self::udp_packet_buffer(receive),
                Self::udp_packet_buffer(preferred),
                None,
            ));
        };
        let fallback = (policy.fallback_buffer_size, policy.fallback_message_count);
        let candidates = [
            (receive_override.unwrap_or(preferred), preferred, true),
            (receive_override.unwrap_or(fallback), fallback, false),
        ];
        for (receive, transmit, is_preferred) in candidates {
            if receive.0 == 0 || receive.1 == 0 || transmit.0 == 0 || transmit.1 == 0 {
                continue;
            }
            let Some(bytes) = receive.0.checked_add(transmit.0) else {
                continue;
            };
            let fits_preferred = !is_preferred
                || self.udp_buffer_usage.preferred_bytes.saturating_add(bytes)
                    <= policy.preferred_budget;
            let fits_total =
                self.udp_buffer_usage.total_bytes.saturating_add(bytes) <= policy.total_budget;
            if !fits_preferred || !fits_total {
                continue;
            }
            self.udp_buffer_usage.total_bytes =
                self.udp_buffer_usage.total_bytes.saturating_add(bytes);
            if is_preferred {
                self.udp_buffer_usage.preferred_bytes =
                    self.udp_buffer_usage.preferred_bytes.saturating_add(bytes);
                self.udp_buffer_usage.preferred_sockets =
                    self.udp_buffer_usage.preferred_sockets.saturating_add(1);
            } else {
                self.udp_buffer_usage.fallback_sockets =
                    self.udp_buffer_usage.fallback_sockets.saturating_add(1);
                tracing::debug!(
                    receive_bytes = receive.0,
                    transmit_bytes = transmit.0,
                    total_bytes = self.udp_buffer_usage.total_bytes,
                    "allocated fallback UDP buffers under memory pressure"
                );
            }
            return Ok((
                Self::udp_packet_buffer(receive),
                Self::udp_packet_buffer(transmit),
                Some(UdpBufferAllocation {
                    bytes,
                    preferred: is_preferred,
                }),
            ));
        }
        self.udp_buffer_usage.rejected_sockets =
            self.udp_buffer_usage.rejected_sockets.saturating_add(1);
        tracing::warn!(
            total_bytes = self.udp_buffer_usage.total_bytes,
            total_budget = policy.total_budget,
            "rejected a new UDP socket because the buffer budget is exhausted"
        );
        Err(Error::udp_buffer_budget_exhausted())
    }

    fn release_udp_buffer_allocation(&mut self, handle: SocketHandle) {
        let Some(index) = self
            .udp_buffer_allocations
            .iter()
            .position(|(candidate, _)| *candidate == handle)
        else {
            return;
        };
        let (_, allocation) = self.udp_buffer_allocations.swap_remove(index);
        self.udp_buffer_usage.total_bytes = self
            .udp_buffer_usage
            .total_bytes
            .saturating_sub(allocation.bytes);
        if allocation.preferred {
            self.udp_buffer_usage.preferred_bytes = self
                .udp_buffer_usage
                .preferred_bytes
                .saturating_sub(allocation.bytes);
            self.udp_buffer_usage.preferred_sockets =
                self.udp_buffer_usage.preferred_sockets.saturating_sub(1);
        } else {
            self.udp_buffer_usage.fallback_sockets =
                self.udp_buffer_usage.fallback_sockets.saturating_sub(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use alloc::format;

    use super::*;
    use crate::netcore::{Command, Config, Netstack, Request, Response, UdpBufferPolicy, flume};

    fn stack() -> Netstack {
        Netstack::new(Config::default(), smoltcp::time::Instant::from_millis(0))
    }

    /// Preferred tier 4 KiB/16 per direction (8 KiB per socket), fallback
    /// 1 KiB/4 (2 KiB per socket). The budgets admit exactly one preferred
    /// and one fallback socket.
    fn budgeted_stack() -> Netstack {
        let config = Config {
            udp_buffer_size: 4096,
            udp_message_count: 16,
            udp_buffer_policy: Some(UdpBufferPolicy {
                fallback_buffer_size: 1024,
                fallback_message_count: 4,
                preferred_budget: 8192,
                total_budget: 8192 + 2048,
            }),
            ..Config::default()
        };
        Netstack::new(config, smoltcp::time::Instant::from_millis(0))
    }

    fn bind(stack: &mut Netstack, port: u16) -> Result<SocketHandle, Error> {
        match stack.process_udp(
            UdpCommand::Bind {
                endpoint: format!("192.0.2.1:{port}").parse().unwrap(),
            },
            None,
        ) {
            Response::Udp(UdpResponse::Bound { handle, .. }) => Ok(handle),
            Response::Error(error) => Err(error),
            _ => panic!("unexpected UDP bind response"),
        }
    }

    #[test]
    fn receive_override_preserves_transmit_and_ordinary_bind_capacities() {
        let mut stack = stack();
        let Response::Udp(UdpResponse::Bound { handle, .. }) = stack.process_udp(
            UdpCommand::BindWithReceiveBuffer {
                endpoint: "192.0.2.1:40001".parse().unwrap(),
                receive_buffer_size: 128 * 1024,
                receive_message_count: 512,
            },
            None,
        ) else {
            panic!("bounded receive bind must succeed");
        };
        let socket = stack.socket_set.get::<udp::Socket>(handle);
        assert_eq!(socket.payload_recv_capacity(), 128 * 1024);
        assert_eq!(socket.packet_recv_capacity(), 512);
        assert_eq!(socket.payload_send_capacity(), stack.config.udp_buffer_size);
        assert_eq!(
            socket.packet_send_capacity(),
            stack.config.udp_message_count
        );
        let Response::Udp(UdpResponse::Bound { handle, .. }) = stack.process_udp(
            UdpCommand::Bind {
                endpoint: "192.0.2.1:40002".parse().unwrap(),
            },
            None,
        ) else {
            panic!("ordinary bind must succeed");
        };
        let socket = stack.socket_set.get::<udp::Socket>(handle);
        assert_eq!(socket.payload_recv_capacity(), stack.config.udp_buffer_size);
        assert_eq!(
            socket.packet_recv_capacity(),
            stack.config.udp_message_count
        );
    }

    #[test]
    fn invalid_receive_override_allocates_no_socket() {
        let mut stack = stack();
        for (bytes, packets) in [(0, 1), (1, 0), (128 * 1024 + 1, 1), (1, 513)] {
            assert!(matches!(
                stack.process_udp(
                    UdpCommand::BindWithReceiveBuffer {
                        endpoint: "192.0.2.1:40001".parse().unwrap(),
                        receive_buffer_size: bytes,
                        receive_message_count: packets
                    },
                    None
                ),
                Response::Error(_)
            ));
            assert_eq!(stack.socket_set.iter().count(), 0);
        }
    }

    #[test]
    fn cancelled_receive_override_bind_reclaims_queued_response_socket() {
        let mut stack = stack();
        let command = || {
            Command::Udp(UdpCommand::BindWithReceiveBuffer {
                endpoint: "192.0.2.1:40001".parse().unwrap(),
                receive_buffer_size: 128 * 1024,
                receive_message_count: 512,
            })
        };
        let (response, result) = flume::bounded(1);
        drop(result);
        stack.process_one_cmd(Request {
            handle: None,
            command: command(),
            resp: response,
            complete_if_channel_dropped: false,
        });
        assert_eq!(stack.socket_set.iter().count(), 0);
        let (response, result) = flume::bounded(1);
        stack.process_one_cmd(Request {
            handle: None,
            command: command(),
            resp: response,
            complete_if_channel_dropped: false,
        });
        assert_eq!(stack.socket_set.iter().count(), 1);
        drop(result);
        // The real async request cancellation guard enqueues this wake. A raw
        // flume receiver drop alone cannot wake an otherwise idle actor.
        let (response, _ignored) = flume::bounded(1);
        stack.process_one_cmd(Request {
            handle: None,
            command: Command::ReapCancelled,
            resp: response,
            complete_if_channel_dropped: true,
        });
        assert_eq!(stack.socket_set.iter().count(), 0);
    }

    #[test]
    fn budgeted_udp_downshifts_then_rejects_and_close_reclaims() {
        let mut stack = budgeted_stack();

        let preferred = bind(&mut stack, 40001).unwrap();
        let socket = stack.socket_set.get::<udp::Socket>(preferred);
        assert_eq!(socket.payload_recv_capacity(), 4096);
        assert_eq!(socket.packet_recv_capacity(), 16);
        assert_eq!(socket.payload_send_capacity(), 4096);
        assert_eq!(socket.packet_send_capacity(), 16);

        // Preferred budget is full, so the next socket downshifts instead
        // of failing.
        let fallback = bind(&mut stack, 40002).unwrap();
        let socket = stack.socket_set.get::<udp::Socket>(fallback);
        assert_eq!(socket.payload_recv_capacity(), 1024);
        assert_eq!(socket.packet_recv_capacity(), 4);
        assert_eq!(socket.payload_send_capacity(), 1024);
        assert_eq!(socket.packet_send_capacity(), 4);
        assert_eq!(stack.udp_buffer_usage.preferred_sockets, 1);
        assert_eq!(stack.udp_buffer_usage.fallback_sockets, 1);
        assert_eq!(stack.udp_buffer_usage.total_bytes, 8192 + 2048);

        // Even a fallback socket no longer fits: reject without disturbing
        // the live sockets.
        let error = bind(&mut stack, 40003).unwrap_err();
        assert!(error.is_udp_buffer_budget_exhausted());
        assert_eq!(stack.socket_set.iter().count(), 2);
        assert_eq!(stack.udp_buffer_usage.rejected_sockets, 1);

        // Closing the fallback socket reclaims its reservation.
        assert!(matches!(
            stack.process_udp(UdpCommand::Close, Some(fallback)),
            Response::Ok
        ));
        assert_eq!(stack.udp_buffer_usage.fallback_sockets, 0);
        assert_eq!(stack.udp_buffer_usage.total_bytes, 8192);
        let fallback = bind(&mut stack, 40003).unwrap();
        assert_eq!(
            stack
                .socket_set
                .get::<udp::Socket>(fallback)
                .payload_recv_capacity(),
            1024
        );

        // Closing the preferred socket lets the next bind take the
        // preferred tier again.
        assert!(matches!(
            stack.process_udp(UdpCommand::Close, Some(preferred)),
            Response::Ok
        ));
        let preferred = bind(&mut stack, 40004).unwrap();
        assert_eq!(
            stack
                .socket_set
                .get::<udp::Socket>(preferred)
                .payload_recv_capacity(),
            4096
        );
        assert_eq!(stack.udp_buffer_usage.preferred_sockets, 1);
        assert_eq!(stack.udp_buffer_usage.total_bytes, 8192 + 2048);
    }

    #[test]
    fn budgeted_receive_override_counts_toward_the_budget() {
        let mut stack = budgeted_stack();
        // Receive override 2 KiB plus preferred transmit 4 KiB fits the
        // preferred budget, and is accounted as preferred.
        let Response::Udp(UdpResponse::Bound { handle, .. }) = stack.process_udp(
            UdpCommand::BindWithReceiveBuffer {
                endpoint: "192.0.2.1:40001".parse().unwrap(),
                receive_buffer_size: 2048,
                receive_message_count: 8,
            },
            None,
        ) else {
            panic!("override bind within budget must succeed");
        };
        let socket = stack.socket_set.get::<udp::Socket>(handle);
        assert_eq!(socket.payload_recv_capacity(), 2048);
        assert_eq!(socket.packet_recv_capacity(), 8);
        assert_eq!(socket.payload_send_capacity(), 4096);
        assert_eq!(stack.udp_buffer_usage.preferred_bytes, 2048 + 4096);
        assert_eq!(stack.udp_buffer_usage.total_bytes, 2048 + 4096);

        // The remaining total budget (10240 - 6144 = 4096) fits a fallback
        // socket but not another preferred one.
        let fallback = bind(&mut stack, 40002).unwrap();
        assert_eq!(
            stack
                .socket_set
                .get::<udp::Socket>(fallback)
                .payload_recv_capacity(),
            1024
        );
        assert_eq!(stack.udp_buffer_usage.total_bytes, 6144 + 2048);
    }
}
