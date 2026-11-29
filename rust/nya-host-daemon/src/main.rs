use std::path::PathBuf;

use anyhow::Result;
use nya_host_core::{AGENT_SOCKET_PATH, CONTROL_SOCKET_PATH};
use nya_host_daemon::{start_daemon, DaemonOptions};

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "info".into()),
        )
        .init();

    let data_dir = std::env::var_os("NYA_DATA_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(nya_host_core::default_data_dir);
    let control_sock = std::env::var_os("NYA_CONTROL_SOCK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(CONTROL_SOCKET_PATH));
    let agent_sock = std::env::var_os("NYA_AGENT_SOCK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(AGENT_SOCKET_PATH));

    let running = start_daemon(DaemonOptions {
        data_dir,
        control_sock,
        agent_sock,
        bind_override: None,
    })
    .await?;

    tracing::info!(
        "nya-host-daemon listening on {}, fp={}, pair={}",
        running.local_addr,
        running.fingerprint,
        running.pairing_code
    );

    tokio::signal::ctrl_c().await?;
    tracing::info!("shutting down nya-host-daemon");
    running.stop();
    Ok(())
}
