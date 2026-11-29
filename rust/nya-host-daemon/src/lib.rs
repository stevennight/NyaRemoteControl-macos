//! NyaRemoteControl macOS Host Daemon core library.
//!
//! Owns the QUIC (UDP + QUIC-over-TCP) server, pairing store, control Unix
//! socket, and binary Unix socket bridge to `nya-host-agent`.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::Result;
use nya_host_core::{agent_tag, HostConfig, PairedClient, PairedStore};
use nya_proto::frame::{datagram_type, stream_type, VideoFrameHeader};
use nya_proto::framing::{expect_msg, read_msg, read_varint, write_msg, write_varint};
use nya_proto::negotiate::{negotiate, LocalVersion};
use nya_proto::pb::{self, control_msg::Msg, input_msg::Ev};
use nya_proto::{now_us, MAX_MESSAGE_LEN, PROTO_MAJOR, PROTO_MINOR};
use nya_transport::endpoint::server_endpoint;
use nya_transport::identity::{peer_fingerprint, Identity};
use nya_transport::invite::Invite;
use nya_transport::pairing::{self, PairingKey, Transcript};
use nya_transport::tcptunnel;
use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, UnixListener};
use tokio::sync::{broadcast, mpsc, Mutex};

#[derive(Clone)]
pub struct AgentVideoFrame {
    pub width: u16,
    pub height: u16,
    pub codec: u8,
    pub flags: u16,
    pub capture_ts_us: u64,
    pub payload: Vec<u8>,
}

pub struct DaemonOptions {
    pub data_dir: PathBuf,
    pub control_sock: PathBuf,
    pub agent_sock: PathBuf,
    pub bind_override: Option<SocketAddr>,
}

struct ActiveClient {
    name: String,
    version: String,
    remote_addr: String,
    since_unix: u64,
}

struct DaemonState {
    data_dir: PathBuf,
    cfg: HostConfig,
    paired: PairedStore,
    identity: Identity,
    fingerprint: String,
    listen: String,
    active_client: Option<ActiveClient>,
    agent_tx: Option<mpsc::UnboundedSender<(u8, Vec<u8>)>>,
    video_tx: broadcast::Sender<AgentVideoFrame>,
    audio_tx: broadcast::Sender<(u64, Vec<u8>)>,
    displays: Vec<pb::DisplayInfo>,
}

pub struct RunningDaemon {
    pub local_addr: SocketAddr,
    pub fingerprint: String,
    pub pairing_code: String,
    shutdown_tx: tokio::sync::watch::Sender<bool>,
}

impl RunningDaemon {
    pub fn stop(self) {
        let _ = self.shutdown_tx.send(true);
    }
}

pub async fn start_daemon(opts: DaemonOptions) -> Result<RunningDaemon> {
    let cfg = HostConfig::load(&opts.data_dir)?;
    let paired = PairedStore::load_or_init(&opts.data_dir)?;
    let identity = Identity::load_or_create(&opts.data_dir)?;
    let fingerprint = identity.fingerprint().to_hex();
    let pairing_code = paired.pairing_code.clone();

    let bind_addr: SocketAddr = opts.bind_override.unwrap_or_else(|| {
        format!("[{}]:{}", cfg.bind, cfg.port)
            .parse()
            .or_else(|_| format!("{}:{}", cfg.bind, cfg.port).parse())
            .unwrap_or_else(|_| ([0, 0, 0, 0], cfg.port).into())
    });

    let udp_endpoint = server_endpoint(bind_addr, &identity)?;
    let local_addr = udp_endpoint.local_addr()?;

    // Also listen on TCP on the same port for QUIC-over-TCP clients.
    let tcp_endpoint = match TcpListener::bind(local_addr).await {
        Ok(tcp_listener) => {
            let sock = tcptunnel::TunnelSocket::new(local_addr);
            let ep = tcptunnel::server_endpoint(sock.clone(), &identity)?;
            tokio::spawn(async move {
                while let Ok((mut tcp, peer)) = tcp_listener.accept().await {
                    let s = sock.clone();
                    tokio::spawn(async move {
                        let mut pre = [0u8; 8];
                        if tcp.read_exact(&mut pre).await.is_ok() && &pre == tcptunnel::PREAMBLE {
                            s.add(tcp, peer);
                        }
                    });
                }
            });
            Some(ep)
        }
        Err(e) => {
            tracing::warn!("TCP tunnel listener on {local_addr} unavailable: {e}");
            None
        }
    };

    let (video_tx, _) = broadcast::channel(32);
    let (audio_tx, _) = broadcast::channel(64);
    let state = Arc::new(Mutex::new(DaemonState {
        data_dir: opts.data_dir,
        cfg,
        paired,
        identity,
        fingerprint: fingerprint.clone(),
        listen: local_addr.to_string(),
        active_client: None,
        agent_tx: None,
        video_tx,
        audio_tx,
        displays: vec![pb::DisplayInfo {
            id: 0,
            name: "Mac Display".into(),
            width: 1920,
            height: 1080,
            x: 0,
            y: 0,
            refresh_hz: 60,
            primary: true,
            gpu_index: 0,
            is_virtual: false,
            hdr: false,
            virtual_index: 0,
        }],
    }));

    let (shutdown_tx, mut shutdown_rx) = tokio::sync::watch::channel(false);

    // 1. Control Unix domain socket (for Main App / CLI).
    let _ = std::fs::remove_file(&opts.control_sock);
    if let Some(p) = opts.control_sock.parent() {
        let _ = std::fs::create_dir_all(p);
    }
    let ctl_listener = UnixListener::bind(&opts.control_sock)?;
    {
        let st = state.clone();
        let mut sh = shutdown_rx.clone();
        let sock_path = opts.control_sock.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = sh.changed() => break,
                    res = ctl_listener.accept() => {
                        let Ok((stream, _)) = res else { break };
                        let st = st.clone();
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
                }
            }
            let _ = std::fs::remove_file(&sock_path);
        });
    }

    // 2. Agent Unix domain socket (for `nya-host-agent`).
    let _ = std::fs::remove_file(&opts.agent_sock);
    if let Some(p) = opts.agent_sock.parent() {
        let _ = std::fs::create_dir_all(p);
    }
    let agent_listener = UnixListener::bind(&opts.agent_sock)?;
    {
        let st = state.clone();
        let mut sh = shutdown_rx.clone();
        let sock_path = opts.agent_sock.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = sh.changed() => break,
                    res = agent_listener.accept() => {
                        let Ok((stream, _)) = res else { break };
                        let st = st.clone();
                        tokio::spawn(async move {
                            handle_agent_connection(st, stream).await;
                        });
                    }
                }
            }
            let _ = std::fs::remove_file(&sock_path);
        });
    }

    // 3. QUIC accept loops (UDP + optional TCP tunnel).
    {
        let st = state.clone();
        let mut sh = shutdown_rx.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = sh.changed() => break,
                    incoming = udp_endpoint.accept() => {
                        let Some(inc) = incoming else { break };
                        let st = st.clone();
                        tokio::spawn(async move {
                            if let Ok(conn) = inc.await {
                                let _ = handle_quic_client(st, conn).await;
                            }
                        });
                    }
                }
            }
        });
    }
    if let Some(tcp_ep) = tcp_endpoint {
        let st = state.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = shutdown_rx.changed() => break,
                    incoming = tcp_ep.accept() => {
                        let Some(inc) = incoming else { break };
                        let st = st.clone();
                        tokio::spawn(async move {
                            if let Ok(conn) = inc.await {
                                let _ = handle_quic_client(st, conn).await;
                            }
                        });
                    }
                }
            }
        });
    }

    Ok(RunningDaemon {
        local_addr,
        fingerprint,
        pairing_code,
        shutdown_tx,
    })
}

async fn handle_agent_connection(state: Arc<Mutex<DaemonState>>, stream: tokio::net::UnixStream) {
    let (mut r, mut w) = stream.into_split();
    let (tx, mut rx) = mpsc::unbounded_channel::<(u8, Vec<u8>)>();
    {
        let mut st = state.lock().await;
        st.agent_tx = Some(tx);
    }

    let writer = tokio::spawn(async move {
        while let Some((tag, payload)) = rx.recv().await {
            let mut hdr = [0u8; 5];
            hdr[0] = tag;
            hdr[1..5].copy_from_slice(&(payload.len() as u32).to_le_bytes());
            if w.write_all(&hdr).await.is_err() || w.write_all(&payload).await.is_err() {
                break;
            }
        }
    });

    let mut hdr = [0u8; 5];
    while r.read_exact(&mut hdr).await.is_ok() {
        let tag = hdr[0];
        let len = u32::from_le_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
        if len > 16 * 1024 * 1024 {
            break;
        }
        let mut buf = vec![0u8; len];
        if r.read_exact(&mut buf).await.is_err() {
            break;
        }
        match tag {
            agent_tag::VIDEO_FRAME if buf.len() >= 18 => {
                let width = u32::from_le_bytes(buf[0..4].try_into().unwrap()) as u16;
                let height = u32::from_le_bytes(buf[4..8].try_into().unwrap()) as u16;
                let codec = buf[8];
                let flags = buf[9] as u16;
                let capture_ts_us = u64::from_le_bytes(buf[10..18].try_into().unwrap());
                let payload = buf[18..].to_vec();
                let st = state.lock().await;
                let _ = st.video_tx.send(AgentVideoFrame {
                    width,
                    height,
                    codec,
                    flags,
                    capture_ts_us,
                    payload,
                });
            }
            agent_tag::AUDIO_OPUS if buf.len() >= 8 => {
                let ts = u64::from_le_bytes(buf[0..8].try_into().unwrap());
                let st = state.lock().await;
                let _ = st.audio_tx.send((ts, buf[8..].to_vec()));
            }
            _ => {}
        }
    }

    writer.abort();
    let mut st = state.lock().await;
    st.agent_tx = None;
}

async fn handle_quic_client(
    state: Arc<Mutex<DaemonState>>,
    conn: nya_transport::quinn::Connection,
) -> Result<()> {
    let Some(client_fp) = peer_fingerprint(&conn) else {
        return Ok(());
    };
    let (mut ctl_tx, mut ctl_rx) = conn.accept_bi().await?;
    let hello: pb::Hello = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;

    let local_ver = LocalVersion::current();
    let neg = match negotiate(&hello, &local_ver) {
        Ok(n) => n,
        Err(reject) => {
            let _ = write_msg(
                &mut ctl_tx,
                &pb::HelloReply {
                    reply: Some(pb::hello_reply::Reply::Reject(reject)),
                },
            )
            .await;
            return Ok(());
        }
    };

    let (server_name, server_fp, already_paired, pairing_code) = {
        let st = state.lock().await;
        let name = if st.cfg.name.is_empty() {
            "Mac".to_owned()
        } else {
            st.cfg.name.clone()
        };
        let fp_hex = client_fp.to_hex();
        let paired = st.paired.clients.iter().any(|c| c.fingerprint == fp_hex);
        (name, st.identity.fingerprint(), paired, st.paired.pairing_code.clone())
    };

    let welcome = pb::Welcome {
        proto_major: PROTO_MAJOR,
        proto_minor: PROTO_MINOR,
        server_name: server_name.clone(),
        server_version: env!("CARGO_PKG_VERSION").into(),
        features: neg.features.iter().copied().collect(),
        needs_pairing: !already_paired,
    };
    write_msg(
        &mut ctl_tx,
        &pb::HelloReply {
            reply: Some(pb::hello_reply::Reply::Welcome(welcome)),
        },
    )
    .await?;

    if !already_paired {
        let server_nonce = pairing::nonce();
        write_msg(
            &mut ctl_tx,
            &pb::ControlMsg {
                msg: Some(Msg::AuthChallenge(pb::AuthChallenge {
                    server_nonce: server_nonce.to_vec(),
                })),
            },
        )
        .await?;

        let resp: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;
        let Some(Msg::AuthResponse(auth)) = resp.msg else {
            return Ok(());
        };
        let Some(key) = PairingKey::from_code(&pairing_code) else {
            return Ok(());
        };
        let tr = Transcript {
            server_nonce: &server_nonce,
            client_nonce: &auth.client_nonce,
            server_fp,
            client_fp,
        };
        if !tr.verify_client(&key, &auth.mac) {
            let _ = write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthResult(pb::AuthResult {
                        ok: false,
                        server_mac: Vec::new(),
                        message: "配对码错误".into(),
                    })),
                },
            )
            .await;
            return Ok(());
        }
        write_msg(
            &mut ctl_tx,
            &pb::ControlMsg {
                msg: Some(Msg::AuthResult(pb::AuthResult {
                    ok: true,
                    server_mac: tr.server_mac(&key),
                    message: String::new(),
                })),
            },
        )
        .await?;

        let mut st = state.lock().await;
        st.paired.clients.push(PairedClient {
            fingerprint: client_fp.to_hex(),
            name: hello.client_name.clone(),
            paired_at: format!("{}", now_us() / 1_000_000),
        });
        let _ = st.paired.save(&st.data_dir);
    }

    // Record active client and send SessionInfo.
    let (displays, mut video_rx, mut audio_rx) = {
        let mut st = state.lock().await;
        st.active_client = Some(ActiveClient {
            name: hello.client_name.clone(),
            version: hello.client_version.clone(),
            remote_addr: conn.remote_address().to_string(),
            since_unix: now_us() / 1_000_000,
        });
        (st.displays.clone(), st.video_tx.subscribe(), st.audio_tx.subscribe())
    };

    write_msg(
        &mut ctl_tx,
        &pb::ControlMsg {
            msg: Some(Msg::SessionInfo(pb::SessionInfo {
                host_name: server_name,
                displays,
                gpus: Vec::new(),
                mic_device: String::new(),
                usb_available: false,
                gamepad_available: false,
                virtual_display_available: true,
            })),
        },
    )
    .await?;

    // Forward incoming client INPUT uni stream to `nya-host-agent`.
    {
        let conn_in = conn.clone();
        let st = state.clone();
        tokio::spawn(async move {
            while let Ok(mut rx) = conn_in.accept_uni().await {
                let st = st.clone();
                tokio::spawn(async move {
                    let Ok(Some(ty)) = read_varint(&mut rx).await else { return };
                    if ty != stream_type::INPUT {
                        return;
                    }
                    while let Ok(Some(inp)) = read_msg::<pb::InputMsg, _>(&mut rx, MAX_MESSAGE_LEN).await {
                        if let Some(ev) = inp.ev {
                            let j = input_event_to_json(ev);
                            let s = st.lock().await;
                            if let Some(tx) = &s.agent_tx {
                                let _ = tx.send((agent_tag::INPUT_JSON, j.to_string().into_bytes()));
                            }
                        }
                    }
                });
            }
        });
    }

    // Forward audio packets from agent to client as QUIC datagrams.
    let audio_task = {
        let conn_a = conn.clone();
        tokio::spawn(async move {
            let mut seq: u32 = 0;
            while let Ok((ts, opus)) = audio_rx.recv().await {
                let mut dg = Vec::with_capacity(13 + opus.len());
                dg.push(datagram_type::AUDIO);
                dg.extend_from_slice(&seq.to_le_bytes());
                dg.extend_from_slice(&ts.to_le_bytes());
                dg.extend_from_slice(&opus);
                seq = seq.wrapping_add(1);
                if conn_a.send_datagram(dg.into()).is_err() {
                    break;
                }
            }
        })
    };

    let mut video_task: Option<tokio::task::JoinHandle<()>> = None;
    let multi_stream = neg.features.contains(&(pb::Feature::MultiStream as u32));

    while let Ok(Some(msg)) = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN).await {
        let Some(m) = msg.msg else { continue };
        match m {
            Msg::Ping(p) => {
                let _ = write_msg(
                    &mut ctl_tx,
                    &pb::ControlMsg {
                        msg: Some(Msg::Pong(pb::Pong {
                            t_us: p.t_us,
                            server_t_us: now_us(),
                        })),
                    },
                )
                .await;
            }
            Msg::StartStream(req) => {
                if let Some(h) = video_task.take() {
                    h.abort();
                }
                let slot = req.slot;
                let stream_id = 1u64;
                let cfg_req = req.config.unwrap_or_default();
                {
                    let st = state.lock().await;
                    if let Some(tx) = &st.agent_tx {
                        let cmd = json!({
                            "display_id": req.display_id,
                            "fps": if cfg_req.fps == 0 { 60 } else { cfg_req.fps },
                            "hevc": cfg_req.codec != pb::Codec::H264 as i32,
                            "bitrate_bps": if cfg_req.bitrate_kbps == 0 { 8_000_000 } else { cfg_req.bitrate_kbps as u64 * 1000 },
                        });
                        let _ = tx.send((agent_tag::START_CAPTURE, cmd.to_string().into_bytes()));
                    }
                }
                let _ = write_msg(
                    &mut ctl_tx,
                    &pb::ControlMsg {
                        msg: Some(Msg::StreamStarted(pb::StreamStarted {
                            display_id: req.display_id,
                            config: Some(cfg_req),
                            stream_id,
                            encoder_name: "videotoolbox".into(),
                            capture_gpu_index: 0,
                            encode_gpu_index: 0,
                            cross_gpu: false,
                            source_width: 1920,
                            source_height: 1080,
                            hdr_tonemapped: false,
                            slot,
                        })),
                    },
                )
                .await;

                let conn_v = conn.clone();
                let mut vrx = video_rx.resubscribe();
                video_task = Some(tokio::spawn(async move {
                    let Ok(mut vtx) = conn_v.open_uni().await else { return };
                    if write_varint(&mut vtx, stream_type::VIDEO).await.is_err() { return }
                    if write_varint(&mut vtx, stream_id).await.is_err() { return }
                    if multi_stream && write_varint(&mut vtx, slot as u64).await.is_err() { return }

                    let mut frame_id: u64 = 1;
                    while let Ok(f) = vrx.recv().await {
                        let hdr = VideoFrameHeader {
                            flags: f.flags,
                            frame_id,
                            capture_ts_us: f.capture_ts_us,
                            width: f.width,
                            height: f.height,
                            codec: f.codec,
                            chroma: pb::Chroma::Yuv420 as u8,
                        };
                        frame_id += 1;
                        let mut packet = Vec::with_capacity(VideoFrameHeader::LEN_V1 + f.payload.len());
                        hdr.write(&mut packet);
                        packet.extend_from_slice(&f.payload);
                        let len = (packet.len() as u32).to_le_bytes();
                        if vtx.write_all(&len).await.is_err() || vtx.write_all(&packet).await.is_err() {
                            break;
                        }
                    }
                }));
            }
            Msg::RequestKeyframe(_) => {
                let st = state.lock().await;
                if let Some(tx) = &st.agent_tx {
                    let _ = tx.send((agent_tag::FORCE_KEYFRAME, Vec::new()));
                }
            }
            Msg::Bye(_) => break,
            _ => {}
        }
    }

    if let Some(h) = video_task {
        h.abort();
    }
    audio_task.abort();
    {
        let mut st = state.lock().await;
        st.active_client = None;
        if let Some(tx) = &st.agent_tx {
            let _ = tx.send((agent_tag::STOP_CAPTURE, Vec::new()));
        }
    }
    Ok(())
}

fn input_event_to_json(ev: Ev) -> serde_json::Value {
    match ev {
        Ev::MouseAbs(m) => json!({ "kind": "mouse_abs", "x": m.x, "y": m.y, "slot": m.slot }),
        Ev::MouseRel(m) => json!({ "kind": "mouse_rel", "dx": m.dx, "dy": m.dy }),
        Ev::MouseButton(b) => json!({ "kind": "mouse_btn", "button": b.button, "down": b.down }),
        Ev::Wheel(w) => json!({ "kind": "wheel", "dx": w.dx, "dy": w.dy }),
        Ev::Key(k) => json!({ "kind": "key", "scancode": k.scancode, "extended": k.extended, "down": k.down }),
        Ev::Text(t) => json!({ "kind": "text", "text": t.text }),
        Ev::ReleaseAll(_) => json!({ "kind": "release_all" }),
        Ev::Gamepad(_) => json!({ "kind": "noop" }),
    }
}

async fn handle_control_line(state: &Arc<Mutex<DaemonState>>, line: &str) -> serde_json::Value {
    let req: serde_json::Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => return json!({ "ok": false, "error": e.to_string() }),
    };
    let cmd = req.get("cmd").and_then(|v| v.as_str()).unwrap_or("");
    let mut st = state.lock().await;
    match cmd {
        "status" => {
            let invite_link = Invite {
                name: if st.cfg.name.is_empty() { "Mac".into() } else { st.cfg.name.clone() },
                addresses: if st.cfg.public_address.is_empty() {
                    vec![st.listen.clone()]
                } else {
                    vec![st.cfg.public_address.clone(), st.listen.clone()]
                },
                fingerprint: Some(st.identity.fingerprint()),
                code: st.paired.pairing_code.clone(),
            }
            .to_link();
            let session = st.active_client.as_ref().map(|c| {
                json!({
                    "client_name": c.name,
                    "client_version": c.version,
                    "remote_addr": c.remote_addr,
                    "since_unix": c.since_unix,
                })
            });
            json!({
                "ok": true,
                "data": {
                    "server_version": env!("CARGO_PKG_VERSION"),
                    "listen": st.listen,
                    "fingerprint": st.fingerprint,
                    "pairing_code": st.paired.pairing_code,
                    "invite_link": invite_link,
                    "agent_connected": st.agent_tx.is_some(),
                    "session": session,
                    "clients": st.paired.clients,
                    "config": st.cfg,
                }
            })
        }
        "reset_pairing_code" => {
            st.paired.pairing_code = PairingKey::generate().to_code();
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
        "set_config" => {
            if let Some(c) = req.get("config") {
                if let Ok(new_cfg) = serde_json::from_value::<HostConfig>(c.clone()) {
                    st.cfg = new_cfg;
                    let _ = st.cfg.save(&st.data_dir);
                    return json!({ "ok": true, "data": { "config": st.cfg } });
                }
            }
            json!({ "ok": false, "error": "invalid config" })
        }
        _ => json!({ "ok": false, "error": format!("unknown cmd: {cmd}") }),
    }
}
