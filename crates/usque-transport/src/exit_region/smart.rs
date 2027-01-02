//! A Smart round never persists a chosen helper. Each run reads fresh
//! directory/account availability and is bound to one physical generation.
use super::*;
use std::net::SocketAddr;
use usque_core::{EndpointPresetRegion, IpPolicy};

/// The built-in IPv6 endpoint among the helpers.
const PRESET: &str = "ipv6";

enum Source {
    Preset(EndpointPresetRegion),
    #[cfg(feature = "wireguard")]
    Proton(
        crate::proton_vpn::regions::Accounts,
        std::vec::IntoIter<crate::proton_vpn::regions::Candidate>,
    ),
    Gate(Option<std::vec::IntoIter<ServerSummary>>),
}

impl Source {
    /// The kind shown in the local UI. Never a server or account.
    fn kind(&self) -> &'static str {
        match self {
            Self::Preset(_) => "ipv6",
            #[cfg(feature = "wireguard")]
            Self::Proton(..) => "proton",
            Self::Gate(_) => "vpngate",
        }
    }
}

/// Interleave candidates into at most `lanes` parallel helper lanes.
fn split_lanes<T>(nodes: Vec<T>, lanes: usize) -> Vec<Vec<T>> {
    let lanes = lanes.min(nodes.len()).max(1);
    let mut out: Vec<Vec<T>> = (0..lanes).map(|_| Vec::new()).collect();
    for (index, node) in nodes.into_iter().enumerate() {
        out[index % lanes].push(node);
    }
    out
}

pub(super) async fn connect(
    profile: &Profile,
    identity: &MasqueTlsIdentity,
    protector: Arc<dyn SocketProtector>,
    telemetry: &ConnectionTelemetry,
    intent: &RegionSelection,
) -> Admission {
    let RegionSelection {
        settings, store, ..
    } = intent;
    let wrong = intent.check.wrong();
    let round = Round::new(true, wrong.len());
    if round.remaining == 0 {
        return Err(RegionError::WrongCountry.into());
    }
    telemetry.begin_region_round(
        settings.target_country(),
        wrong.len(),
        MAX_NODES,
        round.expires,
        Vec::new(),
    );
    let generation = protector.network_generation();
    let country = settings.country.clone();
    let pool = store.clone();
    let excluded = wrong.clone();
    #[cfg(feature = "wireguard")]
    let accounts = intent.accounts.clone();
    let load = tokio::task::spawn_blocking(move || {
        let mut sources = Vec::new();
        let mut unavailable = false;
        #[cfg(feature = "wireguard")]
        if let Some(accounts) = accounts {
            match accounts.candidates(&country, &excluded) {
                Ok(nodes) if !nodes.is_empty() => {
                    // Two helper lanes in parallel: one slow/dead helper
                    // must not serialize the whole round behind it.
                    for lane in split_lanes(nodes, 2) {
                        sources.push(Source::Proton(accounts.clone(), lane.into_iter()));
                    }
                }
                Err(_) => unavailable = true,
                _ => {}
            }
        }
        match pool.cached_region_candidates(&country, &excluded) {
            Ok(Some(nodes)) if nodes.is_empty() => {
                // One lane only: it refreshes the directory through A
                // and then dials; parallel refreshes would duplicate it.
                sources.push(Source::Gate(None));
            }
            Ok(Some(nodes)) => {
                // Up to three helpers race in parallel, interleaved so
                // each lane holds a spread of the ranking; a lane that
                // fails advances to its next node while siblings keep
                // dialing. First admitted carrier wins, the rest are
                // cancelled and cleaned up by the race owner.
                for lane in split_lanes(nodes, 3) {
                    sources.push(Source::Gate(Some(lane.into_iter())));
                }
            }
            Err(_) => unavailable = true,
            Ok(None) => {}
        }
        (sources, unavailable)
    });
    let (mut sources, unavailable) = load.await.map_err(|_| RegionError::DirectoryUnavailable)?;
    if let Some(region) = settings.smart_preset()
        && !wrong.contains(PRESET)
        && identity.endpoint_preset_tier().is_ok()
        && protector.region_ipv6_available()
    {
        sources.insert(0, Source::Preset(region));
    }
    {
        let mut kinds: Vec<&'static str> = Vec::new();
        for source in &sources {
            if !kinds.contains(&source.kind()) {
                kinds.push(source.kind());
            }
        }
        telemetry.region_sources(kinds);
    }
    if sources.is_empty() {
        return Err(if !wrong.is_empty() {
            RegionError::WrongCountry
        } else if unavailable {
            RegionError::DirectoryUnavailable
        } else {
            RegionError::NoNodes
        }
        .into());
    }
    let interrupt = async {
        tokio::select! {
            _ = telemetry.startup_cancelled() => TransportError::TunnelClosed,
            _ = crate::netstack::wait_for_network_change(&protector, generation) => TransportError::UnderlyingNetworkChanged,
        }
    };
    tokio::pin!(interrupt);
    // Resolve dynamic user endpoints once. The Agent replaces authorized
    // batches on update, so independent lookups could withdraw a sibling's
    // authorization while it was opening its socket.
    let mut scoped = telemetry.clone();
    scoped.region_race = true;
    scoped.region_endpoints = tokio::select! {
        biased;
        error = &mut interrupt => return Err(error),
        _ = tokio::time::sleep_until(round.expires) => return Err(RegionError::Timeout.into()),
        endpoints = resolve(profile, identity, &protector) => endpoints?,
    };
    if protector.network_generation() != generation {
        return Err(TransportError::UnderlyingNetworkChanged);
    }
    let winner = race::run(
        sources,
        round,
        |source, cancel, deadline| {
            telemetry.region_attempt_started();
            let attempt = Attempt {
                profile,
                identity,
                protector: protector.clone(),
                telemetry: &scoped,
                generation,
                cancel,
                deadline,
                source: source.kind(),
            };
            Box::pin(dial(source, attempt, settings, store, &wrong))
        },
        interrupt,
    )
    .await?;
    if telemetry.startup_is_cancelled() || generation != protector.network_generation() {
        winner.shutdown().await;
        return Err(TransportError::TunnelClosed);
    }
    Ok(winner)
}

async fn dial(
    source: Source,
    attempt: Attempt<'_>,
    settings: &ExitRegionSettings,
    store: &CatalogueStore,
    wrong: &std::collections::HashSet<String>,
) -> (Option<Source>, Admission) {
    let mut selection = Selection {
        settings,
        store,
        manual: None,
        candidates: None,
        wrong: wrong.clone(),
    };
    let opened_by = |result: Admission, helper: Option<String>| {
        result.map(|admitted| Admitted { helper, ..admitted })
    };
    match source {
        Source::Preset(region) => {
            let result = Box::pin(attempt.run_preset(region)).await;
            (None, opened_by(result, Some(PRESET.into())))
        }
        Source::Gate(nodes) => {
            selection.candidates = nodes;
            let result = Box::pin(attempt.run(&mut selection)).await;
            let mut nodes = selection.candidates.unwrap_or_default();
            let node = nodes.next().map(|node| node.id);
            let next = (nodes.len() > 0).then_some(Source::Gate(Some(nodes)));
            (next, opened_by(result, node))
        }
        #[cfg(feature = "wireguard")]
        Source::Proton(accounts, mut nodes) => {
            let Some(candidate) = nodes.next() else {
                return (None, Err(RegionError::NoNodes.into()));
            };
            let server = candidate.server().to_owned();
            let reader = accounts.clone();
            let prepared = tokio::task::spawn_blocking(move || reader.prepare(candidate)).await;
            let next = (nodes.len() > 0).then_some(Source::Proton(accounts, nodes));
            let Ok(Some(prepared)) = prepared else {
                return (next, Err(RegionError::HelperUnavailable.into()));
            };
            if attempt.cancel.is_cancelled() {
                return (None, Err(TransportError::TunnelClosed));
            }
            selection.manual = Some(&prepared);
            let result = Box::pin(attempt.run(&mut selection)).await;
            (next, opened_by(result, Some(server)))
        }
    }
}

pub(crate) struct Endpoints {
    pub generation: u64,
    pub candidates: Vec<SocketAddr>,
    pub fallback: Option<SocketAddr>,
}

async fn resolve(
    profile: &Profile,
    identity: &MasqueTlsIdentity,
    protector: &Arc<dyn SocketProtector>,
) -> Result<Option<Arc<Endpoints>>, TransportError> {
    if profile.endpoint.subscription_id.is_some() {
        if let Some(sub) = &profile.subscription_endpoint
            && let usque_core::endpoint_subscriptions::SubscriptionEndpointHost::Domain(host) =
                &sub.host
        {
            let resolved = crate::endpoint_subscription::resolve_domain(
                profile,
                host,
                sub.effective_port(profile.endpoint.port),
                protector,
            )
            .await?;
            return Ok(Some(Arc::new(Endpoints {
                generation: resolved.generation,
                candidates: resolved.candidates,
                fallback: None,
            })));
        }
    } else if profile.endpoint.preset_region.is_some() {
        let generation = protector.network_generation().unwrap_or_default();
        let (candidates, fallback) =
            match crate::endpoint_preset::resolve(profile, identity, protector).await {
                Ok(resolved) => (
                    resolved.candidates,
                    (profile.ip_policy == IpPolicy::PreferIpv6)
                        .then(|| profile.endpoint.ipv4_socket()),
                ),
                Err(error) if crate::endpoint_preset::may_fallback(profile, &error) => {
                    (vec![profile.endpoint.ipv4_socket()], None)
                }
                Err(error) => return Err(error),
            };
        return Ok(Some(Arc::new(Endpoints {
            generation,
            candidates,
            fallback,
        })));
    }
    Ok(None)
}
