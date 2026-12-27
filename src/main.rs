use anyhow::Result;
use moviebox_stremio_addon::cache::CacheStore;
use moviebox_stremio_addon::config::AppConfig;
use moviebox_stremio_addon::host_pool::HostPool;
use moviebox_stremio_addon::metrics::ProviderMetrics;
use moviebox_stremio_addon::providers::ProviderHub;
use moviebox_stremio_addon::proxy::ProxyManager;
use moviebox_stremio_addon::remote_config::spawn_remote_config_refresher;
use moviebox_stremio_addon::security::TokenSigner;
use moviebox_stremio_addon::server::{build_router, AppState};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tracing::{error, info};
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() -> Result<()> {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(false)
        .init();

    let config = match AppConfig::load() {
        Ok(c) => Arc::new(c),
        Err(e) => {
            error!("Configuration error: {e}");
            std::process::exit(1);
        }
    };

    let cache = Arc::new(CacheStore::open(&config.sqlite_path)?);
    let signer = TokenSigner::new(&config.secret_key, config.stream_signing_secret.as_deref());
    let api_client = HostPool::build_api_client();
    let stream_client = HostPool::build_stream_client();

    let metrics = Arc::new(ProviderMetrics::new(config.provider_cooldown_secs));
    let hub = Arc::new(ProviderHub::new_with_metrics(
        Arc::clone(&config),
        Arc::clone(&cache),
        signer.clone(),
        api_client.clone(),
        Arc::clone(&metrics),
    ));
    spawn_remote_config_refresher(
        api_client.clone(),
        config.remote_config_url.clone(),
        Arc::clone(&hub),
        config.allow_insecure_test_upstream,
    );
    let proxy = ProxyManager::new_with_clients(
        Arc::clone(&config),
        Arc::clone(&cache),
        signer,
        stream_client,
        api_client,
        metrics,
    );

    // Periodic expired SQLite / memory cache sweep
    let sweep_cache = Arc::clone(&cache);
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(Duration::from_secs(300));
        loop {
            ticker.tick().await;
            sweep_cache.sweep_expired();
        }
    });

    let state = Arc::new(AppState {
        config: Arc::clone(&config),
        cache,
        hub,
        proxy,
    });

    let app = build_router(state);
    // Read PORT dynamically from env so PaaS reverse proxies (Render, Railway, Fly) route cleanly.
    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|v| v.trim().parse::<u16>().ok())
        .unwrap_or(config.port);
    let bind_ip: std::net::IpAddr = config.bind_addr.parse()?;
    let addr = SocketAddr::new(bind_ip, port);
    let listener = TcpListener::bind(addr).await?;

    info!(
        "MovieBox Stremio Addon listening on http://{addr} (prefetch_workers={}, chunk_kb={}, ring_mb={}, hls_max_segs={}, soft_grace_ms={}, cooldown_s={}, hindi_only={})",
        config.prefetch_workers,
        config.chunk_size_bytes / 1024,
        config.ring_buffer_bytes / (1024 * 1024),
        config.hls_max_concurrent_segs,
        config.soft_grace_ms,
        config.provider_cooldown_secs,
        config.hindi_only,
    );
    if let Some(ref base) = config.public_base_url {
        info!("Stremio manifest URL configured under {base}/[SECRET_KEY]/manifest.json");
    }

    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await?;
    Ok(())
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            sig.recv().await;
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
    info!("Shutdown signal received, draining active connections");
}
