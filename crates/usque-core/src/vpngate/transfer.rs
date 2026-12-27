use super::pool::{COUNTRIES_PATH, SERVERS_PATH};
use super::*;
use futures::stream::{FuturesUnordered, StreamExt};
use std::sync::Arc;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Transfer {
    skip_raw: bool,
    index: Option<(PoolIndex, String)>,
    servers: Option<Vec<u8>>,
    countries: Option<Vec<u8>>,
}

impl DirectoryDownloader {
    pub fn node_progress(&self) -> NodeProgress {
        self.node_progress.borrow().clone()
    }
    pub fn cancel_node(&self, operation: &str) {
        let progress = self.node_progress();
        if progress.operation_id == operation {
            self.node_cancel
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .cancel();
            if progress.stage == "complete" {
                let mut prepared = self
                    .prepared_operation
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                if prepared.as_ref().is_some_and(|(id, _)| id == operation)
                    && let Some((_, selection)) = prepared.take()
                {
                    self.store.release_prepared(&selection);
                }
            }
        }
    }
    pub fn cancel_node_for(&self, server: &str) {
        if self.node_progress.borrow().server_id == server {
            self.node_cancel
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .cancel();
        }
    }
    pub fn begin_node(&self, request: &NodeRequest) {
        *self.node_cancel.lock().unwrap_or_else(|e| e.into_inner()) = CancellationToken::new();
        self.node_progress.send_replace(NodeProgress {
            operation_id: request.operation_id.clone(),
            server_id: request.server_id.clone(),
            config_sha256: request.config_sha256.clone(),
            stage: "preparing".into(),
            error: None,
        });
    }
    pub async fn node_operation(
        &self,
        request: &NodeRequest,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        parent: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        request.validate()?;
        if !matches!(
            request.action,
            NodeAction::Prepare | NodeAction::Favorite | NodeAction::UpdateFavorite
        ) {
            return Err(DirectoryError::StaleSelection);
        }
        let cancel = {
            let mut slot = self.node_cancel.lock().unwrap_or_else(|e| e.into_inner());
            let child = parent.child_token();
            if slot.is_cancelled() {
                child.cancel();
            }
            *slot = child.clone();
            child
        };
        self.progress.send_replace(DownloadProgress::default());
        let preparation = self.store.prepare_operation(&request.selection())?;
        let result = async {
            let revision = if matches!(
                request.action,
                NodeAction::Favorite | NodeAction::UpdateFavorite
            ) {
                Some(self.store.favorite_revision(request)?)
            } else {
                None
            };
            self.prepare_node(&request.selection(), &preparation, primary, warp, &cancel)
                .await?;
            if cancel.is_cancelled() {
                return Err(DirectoryError::Cancelled);
            }
            if let Some(revision) = revision {
                preparation.set_favorite(request, revision, &cancel)?;
            } else {
                preparation.retain_draft(&cancel)?;
                *self
                    .prepared_operation
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) =
                    Some((request.operation_id.clone(), request.selection()));
            }
            Ok(())
        }
        .await;
        // Release only this operation's lease, also on errors and cancellation.
        // A prepared draft and committed favorite have independent references.
        drop(preparation);
        self.node_progress.send_modify(|p| {
            if p.operation_id != request.operation_id {
                return;
            }
            p.stage = match &result {
                Ok(()) => "complete",
                Err(DirectoryError::Cancelled) => "cancelled",
                Err(_) => "failed",
            }
            .into();
            p.error = result.as_ref().err().map(ToString::to_string);
        });
        self.set_stage(match &result {
            Ok(()) => DownloadStage::Complete,
            Err(DirectoryError::Cancelled) => DownloadStage::Cancelled,
            Err(_) => DownloadStage::Failed,
        });
        result
    }
    async fn prepare_node(
        &self,
        selection: &Selection,
        preparation: &super::favorites::NodePreparation<'_>,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<ServerSummary, DirectoryError> {
        if let Some(summary) = preparation.prepare_local(cancel)? {
            return Ok(summary);
        }
        // A missing/corrupt pool cache must not strand a selection that the
        // bundled snapshot can resolve (e.g. prepare before any list call,
        // or a read-only cache where seeding could not persist).
        let (pool, _, _, mut skip_raw) = match self.store.load_pool() {
            Ok(Some(pool)) => pool,
            _ => self
                .store
                .pool_or_bundled()
                .ok_or(DirectoryError::StaleSelection)?,
        };
        let node = pool.selected(selection)?.clone();
        if node.summary()?.unsupported_reason.is_some() {
            return Err(DirectoryError::UnsupportedProfile);
        }
        let validate = |bytes: &[u8]| node.configuration(bytes);
        let mut result = self
            .resource(
                primary.as_ref(),
                Some((&pool.index.data_commit, node.config_path())),
                (false, &mut skip_raw),
                cancel,
                &validate,
            )
            .await?;
        if result.is_none() {
            let source = self.open_warp(warp, cancel).await?;
            let retry = self
                .resource(
                    source.as_ref(),
                    Some((&pool.index.data_commit, node.config_path())),
                    (true, &mut skip_raw),
                    cancel,
                    &validate,
                )
                .await;
            source.close().await;
            result = retry?;
        }
        let ((summary, wire), _) = result.ok_or(DirectoryError::Unavailable)?;
        preparation.stage_configuration(summary, wire, cancel)
    }
    pub(super) async fn run_pool(
        &self,
        primary: Arc<dyn CatalogueHttp>,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<(), DirectoryError> {
        let mut transfer = Transfer::default();
        let mut complete = self
            .pool_round(primary.as_ref(), false, &mut transfer, cancel)
            .await?;
        if !complete {
            let source = self.open_warp(warp, cancel).await?;
            let retry = self
                .pool_round(source.as_ref(), true, &mut transfer, cancel)
                .await;
            source.close().await;
            complete = retry?;
        }
        if !complete {
            // Every mirror failed. Keep any existing cache untouched; on a
            // first run seed the bundled snapshot so the list is usable
            // offline instead of blank. Progress keeps the mirror failures.
            if self
                .store
                .load_pool()
                .ok()
                .flatten()
                .is_none_or(|(_, _, source, _)| source == BUNDLED_SOURCE)
                && self.store.load().ok().flatten().is_none()
                && let Some((_, fetched_at, source, _)) = self.store.pool_or_bundled()
            {
                self.progress.send_modify(|p| {
                    p.source_url = Some(source);
                    p.fetched_at_unix_ms = Some(fetched_at);
                });
                return Ok(());
            }
            return Err(DirectoryError::Unavailable);
        }
        let (index, url) = transfer.index.ok_or(DirectoryError::Unavailable)?;
        let catalogue = PoolCatalogue::parse(
            index,
            &transfer.servers.ok_or(DirectoryError::Unavailable)?,
            &transfer.countries.ok_or(DirectoryError::Unavailable)?,
        )?;
        if cancel.is_cancelled() {
            return Err(DirectoryError::Cancelled);
        }
        let time = super::download::now_ms();
        self.store
            .save_pool(&catalogue, time, &url, transfer.skip_raw)?;
        self.progress.send_modify(|p| {
            p.source_url = Some(url);
            p.fetched_at_unix_ms = Some(time);
        });
        Ok(())
    }
    async fn pool_round(
        &self,
        http: &dyn CatalogueHttp,
        through_warp: bool,
        transfer: &mut Transfer,
        cancel: &CancellationToken,
    ) -> Result<bool, DirectoryError> {
        if transfer.index.is_none() {
            let previous = self.store.load_pool().ok().flatten().map(|(p, ..)| p.index);
            let validate = |bytes: &[u8]| {
                let index = PoolIndex::parse(bytes)?;
                if let Some(previous) = &previous {
                    index.not_older_than(previous)?;
                }
                Ok(index)
            };
            transfer.index = self
                .resource(
                    http,
                    None,
                    (through_warp, &mut transfer.skip_raw),
                    cancel,
                    &validate,
                )
                .await?;
        }
        let Some((index, _)) = &transfer.index else {
            return Ok(false);
        };
        for (path, target) in [
            (SERVERS_PATH, &mut transfer.servers),
            (COUNTRIES_PATH, &mut transfer.countries),
        ] {
            if target.is_none() {
                let descriptor = &index.files[path];
                *target = self
                    .resource(
                        http,
                        Some((&index.data_commit, path)),
                        (through_warp, &mut transfer.skip_raw),
                        cancel,
                        &|bytes| {
                            descriptor.verify(bytes, MAX_DIRECTORY_BYTES)?;
                            Ok(bytes.to_vec())
                        },
                    )
                    .await?
                    .map(|(data, _)| data);
            }
        }
        Ok(transfer.servers.is_some() && transfer.countries.is_some())
    }
    async fn open_warp(
        &self,
        warp: &dyn WarpCatalogueSource,
        cancel: &CancellationToken,
    ) -> Result<Arc<dyn CatalogueHttp>, DirectoryError> {
        self.set_stage(DownloadStage::PreparingWarp);
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(DirectoryError::Cancelled),
            result = tokio::time::timeout(Duration::from_secs(30), warp.open(cancel)) => result.map_err(|_| DirectoryError::Timeout).and_then(|r| r),
        };
        if let Err(error) = &result {
            self.failure(DownloadStage::PreparingWarp, None, error);
        }
        result
    }
    async fn resource<'a, T: Send + 'a, F: Fn(&[u8]) -> Result<T, DirectoryError> + Sync + 'a>(
        &self,
        http: &'a dyn CatalogueHttp,
        pinned: Option<(&str, &str)>,
        route: (bool, &mut bool),
        cancel: &CancellationToken,
        validate: &'a F,
    ) -> Result<Option<(T, String)>, DirectoryError> {
        let (through_warp, skip_raw) = route;
        let stage = if through_warp {
            DownloadStage::WarpCdn
        } else {
            DownloadStage::PrimaryCdn
        };
        self.set_stage(stage);
        // Race every source that can serve this resource, mainland-friendly
        // mirrors first. The second wave starts after a short stagger so a
        // fast mirror wins without a dozen parallel downloads of the
        // multi-MiB servers file congesting a slow link; if the first wave
        // hangs (blocked hosts), the rest join instead of waiting for a
        // serial raw-then-CDN timeout chain.
        let mut urls = source_urls(pinned);
        if *skip_raw {
            // Raw timed out on a previous round: do not retry the direct
            // raw host through WARP or for lazy node configs. Mirrors that
            // embed the raw URL stay eligible, and a fresh refresh starts
            // with skip_raw cleared so raw is retried then.
            urls.retain(|url| !url.starts_with("https://raw.githubusercontent.com/"));
        }
        let (first_wave, second_wave) = urls.split_at(4.min(urls.len()));
        let race_cancel = cancel.child_token();
        let mut pending: FuturesUnordered<
            futures::future::BoxFuture<'a, (String, Result<T, DirectoryError>)>,
        > = FuturesUnordered::new();
        launch_wave(&mut pending, first_wave, http, validate, &race_cancel);
        let stagger = tokio::time::sleep(Duration::from_secs(3));
        tokio::pin!(stagger);
        let deadline = tokio::time::sleep(
            urls.first()
                .map(|u| fetch_timeout(u))
                .unwrap_or(RESPONSE_TIMEOUT)
                + Duration::from_secs(5),
        );
        tokio::pin!(deadline);
        let mut second_launched = second_wave.is_empty();
        loop {
            tokio::select! {
                biased;
                _ = cancel.cancelled() => {
                    race_cancel.cancel();
                    return Err(DirectoryError::Cancelled);
                }
                _ = &mut stagger, if !second_launched => {
                    second_launched = true;
                    launch_wave(&mut pending, second_wave, http, validate, &race_cancel);
                }
                _ = &mut deadline => {
                    race_cancel.cancel();
                    self.failure(stage, None, &DirectoryError::Timeout);
                    return Ok(None);
                }
                next = pending.next() => {
                    let Some((url, result)) = next else {
                        if second_launched {
                            return Ok(None);
                        }
                        // First wave exhausted fast; do not wait out the stagger.
                        second_launched = true;
                        launch_wave(&mut pending, second_wave, http, validate, &race_cancel);
                        continue;
                    };
                    match result {
                        Ok(value) => {
                            if url.starts_with("https://raw.githubusercontent.com/") {
                                *skip_raw = false;
                            }
                            race_cancel.cancel();
                            return Ok(Some((value, url)));
                        }
                        Err(DirectoryError::Cancelled) => {
                            if cancel.is_cancelled() {
                                return Err(DirectoryError::Cancelled);
                            }
                        }
                        Err(error) => {
                            if error == DirectoryError::Timeout
                                && url.starts_with("https://raw.githubusercontent.com/")
                            {
                                *skip_raw = true;
                            }
                            self.failure(stage, Some(url), &error);
                        }
                    }
                }
            }
        }
    }
}
/// Push one fetch future per URL in `wave`. A free function (not a closure)
/// so the futures borrow `http`/`validate` for `'a` directly instead of
/// borrowing the closure environment, which cannot escape into `pending`
/// (E0521).
fn launch_wave<'a, T, F>(
    pending: &mut FuturesUnordered<
        futures::future::BoxFuture<'a, (String, Result<T, DirectoryError>)>,
    >,
    wave: &[String],
    http: &'a dyn CatalogueHttp,
    validate: &'a F,
    race_cancel: &CancellationToken,
) where
    T: Send + 'a,
    F: Fn(&[u8]) -> Result<T, DirectoryError> + Sync + 'a,
{
    for url in wave {
        let race = race_cancel.clone();
        let url = url.clone();
        pending.push(Box::pin(async move {
            let result = fetch(http, &url, &race, validate).await;
            (url, result)
        }));
    }
}

async fn fetch<T, F: Fn(&[u8]) -> Result<T, DirectoryError>>(
    http: &dyn CatalogueHttp,
    url: &str,
    cancel: &CancellationToken,
    validate: &F,
) -> Result<T, DirectoryError> {
    let bytes = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err(DirectoryError::Cancelled),
        result = tokio::time::timeout(fetch_timeout(url), http.get(url, cancel)) => result.map_err(|_| DirectoryError::Timeout)??,
    };
    if bytes.len() > response_limit(url) {
        return Err(DirectoryError::SizeLimit);
    }
    if cancel.is_cancelled() {
        return Err(DirectoryError::Cancelled);
    }
    validate(&bytes)
}
