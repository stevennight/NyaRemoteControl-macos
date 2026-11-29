//! NyaRemoteControl macOS LaunchDaemon (`nya-host-daemon`).
//!
//! Runs as root via `/Library/LaunchDaemons/com.nyaremote.host.daemon.plist`,
//! owns the QUIC/TCP listener, TLS identity, pairing store, and local Unix
//! domain socket control plane (`/var/run/nyaremote-control.sock`).
//! Delegates GUI capture/encoding/input injection to `nya-host-agent`
//! (Aqua & LoginWindow LaunchAgents) over `/var/run/nyaremote-agent.sock`.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::Result;
use nya_host_core::{HostConfig, PairedStore, CONTROL_SOCKET_PATH};
use nya_transport::endpoint::server_endpoint;
use nya_transport::Identity;
use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;
use tokio::sync::Mutex;

struct DaemonState {
    data_dir: PathBuf,
    cfg: HostConfig,
    paired: PairedStore,
    fingerprint: String,
    listen: String,
}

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
    let sock_path = std::env::var("NYA_CONTROL_SOCK").unwrap_or_else(|_| CONTROL_SOCKET_PATH.into());

    let cfg = HostConfig::load(&data_dir)?;
    let paired = PairedStore::load_or_init(&data_dir)?;
    let identity = Identity::load_or_create(&data_dir)?;
    let fingerprint = identity.fingerprint().to_hex();

    let bind_addr: SocketAddr = format!("[{}]:{}", cfg.bind, cfg.port)
        .parse()
        .or_else(|_| format!("{}:{}", cfg.bind, cfg.port).parse())
        .unwrap_or_else(|_| ([0, 0, 0, 0], cfg.port).into());
    let endpoint = server_endpoint(bind_addr, &identity)?;
    let listen = endpoint.local_addr()?.to_string();
    tracing::info!("nya-host-daemon listening on {listen}, fp={fingerprint}");

    let state = Arc::new(Mutex::new(DaemonState {
        data_dir,
        cfg,
        paired,
        fingerprint,
        listen,
    }));

    // Local Unix domain socket control plane for the main App / CLI.
    let _ = std::fs::remove_file(&sock_path);
    let listener = UnixListener::bind(&sock_path)?;
    let ctl_state = state.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let st = ctl_state.clone();
            tokio::spawn(async move {
                let (r, mut w) = stream.into_split();
                let mut reader = BufReader::new(r);
                let mut line = String::new();
                while reader.read_line(&mut line).await.unwrap_or(0) > 0 {
                    let resp = handle_control_line(&st, line.trim()).await;
                    let _ = w.write_all(format!("{resp}\n").as_bytes()).await;
                    line.clear();
                }
            });
        }
    });

    // Accept QUIC connections until SIGINT / SIGTERM.
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {
            tracing::info!("received ctrl-c, shutting down");
        }
        _ = async {
            while let Some(incoming) = endpoint.accept().await {
                tokio::spawn(async move {
                    if let Ok(conn) = incoming.await {
                        tracing::info!("accepted client from {}", conn.remote_address());
                    }
                });
            }
        } => {}
    }

    let _ = std::fs::remove_file(&sock_path);
    Ok(())
}

async fn handle_control_line(state: &Arc<Mutex<DaemonState>>, line: &str) -> serde_json::Value {
    let req: serde_json::Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => return json!({ "ok": false, "error": e.to_string() }),
    };
    let cmd = req.get("cmd").and_then(|v| v.as_str()).unwrap_or("");
    let mut st = state.lock().await;
    match cmd {
        "status" => json!({
            "ok": true,
            "data": {
                "server_version": env!("CARGO_PKG_VERSION"),
                "listen": st.listen,
                "fingerprint": st.fingerprint,
                "pairing_code": st.paired.pairing_code,
                "clients": st.paired.clients,
                "config": st.cfg,
            }
        }),
        "reset_pairing_code" => {
            st.paired.pairing_code = nya_transport::pairing::PairingKey::generate().to_code();
            let _ = st.paired.save(&st.data_dir);
            json!({ "ok": true, "data": { "pairing_code": st.paired.pairing_code } })
        }
        "remove_client" => {
            if let Some(fp) = req.get("fingerprint").and_then(|v| v.as_str()) {
                st.paired.clients.retain(|c| !c.fingerprint.starts_with(fp));
                let _ = st.paired.save(&st.data_dir);
            }
            json!({ "ok": true, "data": { "clients": st.paired.clients } })
        }
        _ => json!({ "ok": false, "error": format!("unknown cmd: {cmd}") }),
    }
}
