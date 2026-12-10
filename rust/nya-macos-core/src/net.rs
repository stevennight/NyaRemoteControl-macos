//! QUIC (UDP & QUIC-over-TCP) session loop: handshake, pairing, auto-reconnect,
//! full StreamConfig/DisplaySetup, video streams/datagrams, audio/mic datagrams,
//! input stream, cursor stream, clipboard, file transfers & shared folders.

use std::collections::BTreeSet;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use nya_proto::frame::{datagram_type, stream_type};
use nya_proto::framing::{expect_msg, read_msg, read_varint, write_msg, write_varint};
use nya_proto::pb::{self, control_msg::Msg, Feature};
use nya_proto::{
    now_us, DEFAULT_PORT, MAX_MESSAGE_LEN, MAX_VIDEO_FRAME_LEN, MIN_PROTO_MAJOR, PROTO_MAJOR,
    PROTO_MINOR,
};
use nya_transport::endpoint::{client_endpoint, connect, resolve};
use nya_transport::identity::{peer_fingerprint, Fingerprint, Identity};
use nya_transport::pairing::{self, PairingKey, Transcript};
use nya_transport::{files, tcptunnel, videodgram};
use serde_json::json;
use tokio::io::AsyncReadExt;
use tokio::sync::mpsc;

use crate::session::{ctl, NetCmd, Shared, StartConfig};

fn macos_features(cfg: &StartConfig) -> Vec<u32> {
    let mut f = vec![
        Feature::Audio as u32,
        Feature::LocalCursor as u32,
        Feature::ClipboardText as u32,
        Feature::StaticRefine as u32,
        Feature::Sas as u32,
        Feature::MultiGpuInfo as u32,
        Feature::FileTransfer as u32,
        Feature::ClipboardImage as u32,
        Feature::Microphone as u32,
        Feature::Gamepad as u32,
        Feature::VirtualDisplay as u32,
        Feature::ClipboardFiles as u32,
        Feature::MultiStream as u32,
        Feature::MultiClient as u32,
        Feature::VideoDatagram as u32,
        Feature::FolderMount as u32,
        Feature::Print as u32,
        Feature::TextInput as u32,
        Feature::TcpFiles as u32,
    ];
    if cfg.has_444 {
        f.push(Feature::Yuv444 as u32);
    }
    if cfg.hdr && cfg.has_10bit {
        f.push(Feature::Hdr as u32);
    }
    f
}

fn build_stream_config(cfg: &StartConfig) -> pb::StreamConfig {
    let codec = match cfg.codec.as_str() {
        "h264" => pb::Codec::H264 as i32,
        "hevc" => pb::Codec::Hevc as i32,
        "av1" => pb::Codec::Av1 as i32,
        _ => pb::Codec::Unspecified as i32,
    };
    let chroma = match cfg.chroma.as_str() {
        "444" if cfg.has_444 => pb::Chroma::Yuv444 as i32,
        "420" => pb::Chroma::Yuv420 as i32,
        _ => pb::Chroma::Unspecified as i32,
    };
    let mode = match cfg.mode.as_str() {
        "game" => pb::StreamMode::Game as i32,
        _ => pb::StreamMode::Office as i32,
    };
    let bitrate_policy = match cfg.bitrate_policy.as_str() {
        "quality" => pb::BitratePolicy::Quality as i32,
        "balanced" => pb::BitratePolicy::Balanced as i32,
        "smooth" => pb::BitratePolicy::Smooth as i32,
        "fixed" => pb::BitratePolicy::Fixed as i32,
        _ => pb::BitratePolicy::Unspecified as i32,
    };
    let video_transport = match cfg.video_transport.as_str() {
        "stream" => pb::VideoTransport::Stream as i32,
        "datagram" => pb::VideoTransport::Datagram as i32,
        _ => pb::VideoTransport::Auto as i32,
    };
    let bitrate_kbps = if cfg.unlimited_bitrate { 80_000 } else { cfg.bitrate_kbps };
    pb::StreamConfig {
        codec,
        chroma,
        width: 0,
        height: 0,
        fps: cfg.max_fps,
        bitrate_kbps,
        mode,
        bitrate_policy,
        video_transport,
        hdr: cfg.hdr && cfg.has_10bit,
    }
}

fn build_display_setup(cfg: &StartConfig) -> Option<pb::DisplaySetup> {
    if cfg.vd_count == 0 && !cfg.physical_off && !cfg.block_input {
        return None;
    }
    let count = cfg.vd_count.min(4);
    let virtual_screens = (0..count)
        .map(|_| pb::VirtualScreen {
            width: cfg.vd_width,
            height: cfg.vd_height,
            refresh_hz: cfg.max_fps,
            scale_percent: cfg.vd_scale_percent,
        })
        .collect();
    Some(pb::DisplaySetup {
        virtual_screens,
        physical_off: cfg.physical_off && count > 0,
        block_local_input: cfg.block_input,
    })
}

fn build_start_stream(cfg: &StartConfig, slot: u32, display_id: u32) -> pb::StartStream {
    pb::StartStream {
        display_id,
        config: Some(build_stream_config(cfg)),
        encoder_preference: if cfg.encoder == "auto" {
            String::new()
        } else {
            cfg.encoder.clone()
        },
        display_setup: if slot == 0 { build_display_setup(cfg) } else { None },
        slot,
    }
}

async fn connect_one(
    addr: SocketAddr,
    identity: &Identity,
    pinned: Option<Fingerprint>,
    transport_pref: &str,
) -> Result<(nya_transport::quinn::Endpoint, nya_transport::quinn::Connection, &'static str)> {
    if transport_pref == "tcp" {
        let ep = tcptunnel::client_endpoint(addr).await?;
        let conn = tokio::time::timeout(Duration::from_secs(6), connect(&ep, addr, identity, pinned))
            .await
            .map_err(|_| anyhow!("TCP 连接 {addr} 超时"))??;
        return Ok((ep, conn, "tcp"));
    }

    let udp_res: Result<_> = async {
        let ep = client_endpoint(addr)?;
        let conn = tokio::time::timeout(Duration::from_secs(5), connect(&ep, addr, identity, pinned))
            .await
            .map_err(|_| anyhow!("UDP 连接 {addr} 超时"))??;
        Ok((ep, conn, "udp"))
    }
    .await;

    if udp_res.is_ok() || transport_pref == "udp" {
        return udp_res;
    }

    // `auto`: fallback to QUIC over TCP if UDP failed.
    tracing::info!("UDP to {addr} failed, falling back to QUIC-over-TCP");
    let ep = tcptunnel::client_endpoint(addr).await?;
    let conn = tokio::time::timeout(Duration::from_secs(6), connect(&ep, addr, identity, pinned))
        .await
        .map_err(|_| anyhow!("TCP 回退连接 {addr} 超时"))??;
    Ok((ep, conn, "tcp"))
}

enum LoopOutcome {
    UserQuit,
    SwitchTransport { learned_fp: Option<String>, last_addr: Option<String> },
    Dropped { err: anyhow::Error, learned_fp: Option<String>, last_addr: Option<String> },
    Fatal(anyhow::Error),
}

pub async fn run(
    _data_dir: PathBuf,
    identity: Identity,
    mut cfg: StartConfig,
    shared: Arc<Shared>,
    mut cmds: mpsc::UnboundedReceiver<NetCmd>,
) {
    let mut ever_connected = false;
    let mut attempt: u32 = 0;

    loop {
        match run_once(&identity, &mut cfg, &shared, &mut cmds, ever_connected).await {
            LoopOutcome::UserQuit => {
                shared.emit(json!({ "type": "disconnected", "reason": "" }));
                return;
            }
            LoopOutcome::Fatal(e) => {
                tracing::warn!("session failed: {e:#}");
                shared.emit(json!({ "type": "disconnected", "reason": format!("{e:#}") }));
                return;
            }
            LoopOutcome::SwitchTransport { learned_fp, last_addr } => {
                if let Some(fp) = learned_fp {
                    cfg.fingerprint = fp;
                }
                if let Some(a) = last_addr {
                    cfg.address = a;
                    cfg.addresses.clear();
                }
                ever_connected = true;
                attempt = 0;
                shared.emit(json!({ "type": "reconnecting", "attempt": 1, "reason": "切换传输方式" }));
            }
            LoopOutcome::Dropped { err, learned_fp, last_addr } => {
                if let Some(fp) = learned_fp {
                    cfg.fingerprint = fp;
                }
                if let Some(a) = last_addr {
                    cfg.address = a;
                    cfg.addresses.clear();
                }
                ever_connected = true;
                attempt += 1;
                if attempt > 24 {
                    shared.emit(json!({ "type": "disconnected", "reason": format!("重连超时：{err:#}") }));
                    return;
                }
                let backoff = Duration::from_secs((attempt as u64).min(5));
                shared.emit(json!({ "type": "reconnecting", "attempt": attempt, "reason": format!("{err:#}") }));
                tokio::select! {
                    _ = tokio::time::sleep(backoff) => {}
                    cmd = cmds.recv() => {
                        if matches!(cmd, None | Some(NetCmd::Quit)) {
                            shared.emit(json!({ "type": "disconnected", "reason": "" }));
                            return;
                        }
                    }
                }
            }
        }
    }
}

async fn run_once(
    identity: &Identity,
    cfg: &mut StartConfig,
    shared: &Arc<Shared>,
    cmds: &mut mpsc::UnboundedReceiver<NetCmd>,
    is_reconnect: bool,
) -> LoopOutcome {
    let mut candidates: Vec<String> = Vec::new();
    if !cfg.addresses.is_empty() {
        candidates.extend(cfg.addresses.iter().cloned());
    }
    if !cfg.address.is_empty() && !candidates.contains(&cfg.address) {
        candidates.insert(0, cfg.address.clone());
    }
    if candidates.is_empty() {
        return LoopOutcome::Fatal(anyhow!("未指定被控端地址"));
    }

    if !is_reconnect {
        shared.emit(json!({ "type": "connecting", "address": candidates[0] }));
    }
    let pinned = if cfg.fingerprint.is_empty() {
        None
    } else {
        match Fingerprint::from_hex(&cfg.fingerprint) {
            Some(f) => Some(f),
            None => return LoopOutcome::Fatal(anyhow!("无效的证书指纹")),
        }
    };

    let mut last_err = anyhow!("无法连接到被控端");
    let mut connected_pair = None;
    for target_str in &candidates {
        let addr = match resolve(target_str, DEFAULT_PORT) {
            Ok(a) => a,
            Err(e) => {
                last_err = e;
                continue;
            }
        };
        match connect_one(addr, identity, pinned, &cfg.transport).await {
            Ok((ep, c, via)) => {
                connected_pair = Some((target_str.clone(), ep, c, via));
                break;
            }
            Err(e) => last_err = e,
        }
    }
    let Some((target_str, _endpoint, conn, via)) = connected_pair else {
        return if is_reconnect {
            LoopOutcome::Dropped { err: last_err, learned_fp: None, last_addr: None }
        } else {
            LoopOutcome::Fatal(last_err)
        };
    };

    let Some(server_fp) = peer_fingerprint(&conn) else {
        return LoopOutcome::Fatal(anyhow!("被控端未提供证书指纹"));
    };
    let client_fp = identity.fingerprint();

    let (mut ctl_tx, mut ctl_rx) = match conn.open_bi().await {
        Ok(p) => p,
        Err(e) => return LoopOutcome::Fatal(anyhow!("打开控制流失败：{e}")),
    };
    let offered = macos_features(cfg);
    let hello = pb::Hello {
        proto_major: PROTO_MAJOR,
        proto_minor: PROTO_MINOR,
        min_proto_major: MIN_PROTO_MAJOR,
        client_name: cfg.client_name.clone(),
        client_version: env!("CARGO_PKG_VERSION").into(),
        features: offered.clone(),
    };
    if let Err(e) = write_msg(&mut ctl_tx, &hello).await {
        return LoopOutcome::Fatal(e.into());
    }

    let reply: pb::HelloReply = match expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await {
        Ok(r) => r,
        Err(e) => return LoopOutcome::Fatal(e.into()),
    };
    let welcome = match reply.reply {
        Some(pb::hello_reply::Reply::Welcome(w)) => w,
        Some(pb::hello_reply::Reply::Reject(r)) => {
            return LoopOutcome::Fatal(anyhow!("被控端拒绝连接：{}", r.message));
        }
        None => return LoopOutcome::Fatal(anyhow!("被控端返回空握手应答")),
    };

    let offered_set: BTreeSet<u32> = offered.into_iter().collect();
    let active_features: BTreeSet<u32> = welcome
        .features
        .iter()
        .copied()
        .filter(|f| offered_set.contains(f))
        .collect();

    if welcome.needs_pairing {
        let challenge_msg: pb::ControlMsg = match expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await {
            Ok(m) => m,
            Err(e) => return LoopOutcome::Fatal(e.into()),
        };
        let challenge = match challenge_msg.msg {
            Some(Msg::AuthChallenge(c)) => c,
            _ => return LoopOutcome::Fatal(anyhow!("预期配对质询消息")),
        };

        let code = if !cfg.pairing_code.is_empty() {
            cfg.pairing_code.clone()
        } else {
            match shared.ask_pairing_code(&welcome.server_name).await {
                Some(c) => c,
                None => return LoopOutcome::UserQuit,
            }
        };
        let Some(key) = PairingKey::from_code(&code) else {
            return LoopOutcome::Fatal(anyhow!("配对码格式无效"));
        };
        let client_nonce = pairing::nonce();
        let transcript = Transcript {
            server_nonce: &challenge.server_nonce,
            client_nonce: &client_nonce,
            server_fp,
            client_fp,
        };
        let mac = transcript.client_mac(&key);
        if let Err(e) = write_msg(
            &mut ctl_tx,
            &ctl(Msg::AuthResponse(pb::AuthResponse {
                client_nonce: client_nonce.to_vec(),
                mac,
            })),
        )
        .await
        {
            return LoopOutcome::Fatal(e.into());
        }

        let result_msg: pb::ControlMsg = match expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await {
            Ok(m) => m,
            Err(e) => return LoopOutcome::Fatal(e.into()),
        };
        match result_msg.msg {
            Some(Msg::AuthResult(r)) if r.ok => {
                if !transcript.verify_server(&key, &r.server_mac) {
                    return LoopOutcome::Fatal(anyhow!("被控端配对证明校验失败"));
                }
            }
            Some(Msg::AuthResult(r)) => return LoopOutcome::Fatal(anyhow!("配对失败：{}", r.message)),
            _ => return LoopOutcome::Fatal(anyhow!("预期配对结果消息")),
        }
    } else if pinned.is_none() {
        let ok = shared
            .ask_verify_fingerprint(&welcome.server_name, &server_fp.to_hex())
            .await;
        if !ok {
            return LoopOutcome::UserQuit;
        }
    }

    let fp_hex = server_fp.to_hex();
    shared.emit(json!({
        "type": "connected",
        "server_name": welcome.server_name,
        "server_version": welcome.server_version,
        "fingerprint": fp_hex,
        "address": target_str,
        "transport": via,
    }));

    // Advertise ClientCaps.
    let mut decoders = vec![pb::CodecCap {
        codec: pb::Codec::H264 as i32,
        chroma: if cfg.has_444 { pb::Chroma::Yuv444 as i32 } else { pb::Chroma::Yuv420 as i32 },
        max_width: 4096,
        max_height: 2160,
        hardware: true,
        ten_bit: false,
    }];
    if cfg.has_hevc {
        decoders.push(pb::CodecCap {
            codec: pb::Codec::Hevc as i32,
            chroma: if cfg.has_444 { pb::Chroma::Yuv444 as i32 } else { pb::Chroma::Yuv420 as i32 },
            max_width: 7680,
            max_height: 4320,
            hardware: true,
            ten_bit: cfg.has_10bit,
        });
    }
    if cfg.has_av1 {
        decoders.push(pb::CodecCap {
            codec: pb::Codec::Av1 as i32,
            chroma: pb::Chroma::Yuv420 as i32,
            max_width: 7680,
            max_height: 4320,
            hardware: true,
            ten_bit: cfg.has_10bit,
        });
    }
    if let Err(e) = write_msg(
        &mut ctl_tx,
        &ctl(Msg::ClientCaps(pb::ClientCaps {
            decoders,
            max_width: 7680,
            max_height: 4320,
            max_fps: cfg.max_fps,
        })),
    )
    .await
    {
        return LoopOutcome::Dropped { err: e.into(), learned_fp: Some(fp_hex), last_addr: Some(target_str) };
    }

    // Announce initial shared folders if configured.
    if active_features.contains(&(Feature::FolderMount as u32)) && !cfg.shared_folders.is_empty() {
        let folders = cfg
            .shared_folders
            .iter()
            .map(|f| pb::SharedFolder {
                name: f.name.clone(),
                read_only: f.read_only,
            })
            .collect();
        let _ = write_msg(&mut ctl_tx, &ctl(Msg::SharedFolders(pb::SharedFolders { folders }))).await;
    }

    let mut input_tx = match conn.open_uni().await {
        Ok(s) => s,
        Err(e) => {
            return LoopOutcome::Dropped { err: e.into(), learned_fp: Some(fp_hex), last_addr: Some(target_str) };
        }
    };
    if let Err(e) = write_varint(&mut input_tx, stream_type::INPUT).await {
        return LoopOutcome::Dropped { err: e.into(), learned_fp: Some(fp_hex), last_addr: Some(target_str) };
    }

    let file_link = Arc::new(files::FileLink::new(conn.clone()));
    let downloads_dir = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("Downloads")
        .join("NyaRemoteControl");

    // Incoming uni streams (video, cursor, file).
    let multi_stream = active_features.contains(&(Feature::MultiStream as u32));
    {
        let conn_u = conn.clone();
        let sh = shared.clone();
        let fl = file_link.clone();
        let dl_dir = downloads_dir.clone();
        tokio::spawn(async move {
            while let Ok(mut rx) = conn_u.accept_uni().await {
                let sh = sh.clone();
                let fl = fl.clone();
                let dl_dir = dl_dir.clone();
                tokio::spawn(async move {
                    let Ok(Some(ty)) = read_varint(&mut rx).await else { return };
                    match ty {
                        stream_type::VIDEO => {
                            let Ok(Some(stream_id)) = read_varint(&mut rx).await else { return };
                            let slot = if multi_stream {
                                read_varint(&mut rx).await.ok().flatten().unwrap_or(0) as u32
                            } else {
                                0
                            };
                            let mut len_buf = [0u8; 4];
                            while rx.read_exact(&mut len_buf).await.is_ok() {
                                let len = u32::from_le_bytes(len_buf) as usize;
                                if len == 0 || len > MAX_VIDEO_FRAME_LEN {
                                    break;
                                }
                                let mut frame = vec![0u8; len];
                                if rx.read_exact(&mut frame).await.is_err() {
                                    break;
                                }
                                sh.deliver_video(slot, stream_id, frame);
                            }
                        }
                        stream_type::CURSOR => {
                            while let Ok(Some(cmsg)) = read_msg::<pb::CursorMsg, _>(&mut rx, MAX_MESSAGE_LEN).await {
                                match cmsg.msg {
                                    Some(pb::cursor_msg::Msg::Shape(s)) => {
                                        let b64 = base64::Engine::encode(
                                            &base64::engine::general_purpose::STANDARD,
                                            &s.rgba,
                                        );
                                        sh.emit(json!({
                                            "type": "cursor_shape",
                                            "id": s.id,
                                            "width": s.width,
                                            "height": s.height,
                                            "hot_x": s.hot_x,
                                            "hot_y": s.hot_y,
                                            "rgba_b64": b64,
                                        }));
                                    }
                                    Some(pb::cursor_msg::Msg::State(st)) => {
                                        sh.emit(json!({
                                            "type": "cursor_state",
                                            "shape_id": st.shape_id,
                                            "visible": st.visible,
                                            "x": st.x,
                                            "y": st.y,
                                            "slot": st.slot,
                                        }));
                                    }
                                    None => {}
                                }
                            }
                        }
                        stream_type::FILE => {
                            let Ok(hdr) = files::read_header(&mut rx).await else { return };
                            let purpose = pb::FilePurpose::try_from(hdr.purpose).unwrap_or(pb::FilePurpose::Save);
                            let flag = fl.cancels().flag(hdr.transfer_id);
                            let mut crx = files::Cancellable::new(&mut rx, flag);
                            match purpose {
                                pb::FilePurpose::ClipboardImage => {
                                    if hdr.size <= files::MAX_IMAGE_BYTES {
                                        let mut bytes = vec![0u8; hdr.size as usize];
                                        if crx.read_exact(&mut bytes).await.is_ok() {
                                            let b64 = base64::Engine::encode(
                                                &base64::engine::general_purpose::STANDARD,
                                                &bytes,
                                            );
                                            sh.emit(json!({ "type": "clipboard_image", "dib_b64": b64 }));
                                        }
                                    }
                                }
                                pb::FilePurpose::Print => {
                                    let print_dir = dl_dir.join("打印");
                                    if let Ok(saved) = files::receive_to_dir(&mut crx, &hdr, &print_dir, |_| {}).await {
                                        sh.emit(json!({
                                            "type": "print_pdf",
                                            "path": saved.to_string_lossy(),
                                            "name": hdr.name,
                                        }));
                                    }
                                }
                                _ => {
                                    let mut done: u64 = 0;
                                    let total = hdr.size;
                                    let tid = hdr.transfer_id;
                                    let name = hdr.name.clone();
                                    let mut last_emit = std::time::Instant::now() - Duration::from_secs(1);
                                    let sh_p = sh.clone();
                                    let res = files::receive_to_dir(&mut crx, &hdr, &dl_dir, |n| {
                                        done = done.saturating_add(n);
                                        if last_emit.elapsed() >= Duration::from_millis(120) {
                                            last_emit = std::time::Instant::now();
                                            sh_p.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "recv",
                                                "name": name,
                                                "done": done,
                                                "total": total,
                                                "finished": false,
                                                "ok": true,
                                            }));
                                        }
                                    })
                                    .await;
                                    match res {
                                        Ok(saved) => {
                                            sh.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "recv",
                                                "name": hdr.name,
                                                "done": total,
                                                "total": total,
                                                "finished": true,
                                                "ok": true,
                                            }));
                                            sh.emit(json!({
                                                "type": "file_received",
                                                "transfer_id": hdr.transfer_id,
                                                "path": saved.to_string_lossy(),
                                                "name": hdr.name,
                                                "purpose": hdr.purpose,
                                            }));
                                        }
                                        Err(_) => {
                                            sh.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "recv",
                                                "name": hdr.name,
                                                "done": done,
                                                "total": total,
                                                "finished": true,
                                                "ok": false,
                                            }));
                                        }
                                    }
                                }
                            }
                        }
                        _ => {}
                    }
                });
            }
        });
    }

    // Incoming bi streams (shared folders FS requests).
    {
        let conn_b = conn.clone();
        let sh = shared.clone();
        tokio::spawn(async move {
            while let Ok((send, mut recv)) = conn_b.accept_bi().await {
                let sh = sh.clone();
                tokio::spawn(async move {
                    let Ok(Some(ty)) = read_varint(&mut recv).await else { return };
                    if ty == stream_type::FS {
                        let shares = sh.shares.lock().unwrap().clone();
                        let _ = nya_transport::folders::serve_stream(send, recv, shares).await;
                    }
                });
            }
        });
    }

    // Incoming datagrams (audio + FEC video).
    {
        let conn_d = conn.clone();
        let sh = shared.clone();
        tokio::spawn(async move {
            let mut vrx = videodgram::Reassembler::new(MAX_VIDEO_FRAME_LEN);
            while let Ok(dg) = conn_d.read_datagram().await {
                if dg.is_empty() {
                    continue;
                }
                match dg[0] {
                    datagram_type::AUDIO => sh.deliver_audio(dg.to_vec()),
                    datagram_type::VIDEO => {
                        if let Some(frame) = vrx.push(&dg) {
                            sh.record_dgram_stats(vrx.take_stats());
                            sh.deliver_video(frame.slot as u32, frame.stream_id, frame.data);
                        }
                    }
                    _ => {}
                }
            }
        });
    }

    let mut ping_interval = tokio::time::interval(Duration::from_secs(2));
    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            _ = ping_interval.tick() => {
                let _ = write_msg(&mut ctl_tx, &ctl(Msg::Ping(pb::Ping { t_us: now_us() }))).await;
            }
            msg = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN) => {
                match msg {
                    Ok(Some(m)) => handle_control_msg(m, shared, cfg, &file_link, identity, server_fp, conn.remote_address(), &downloads_dir),
                    Ok(None) => return LoopOutcome::UserQuit,
                    Err(e) => {
                        return LoopOutcome::Dropped {
                            err: anyhow!("控制流断开：{e}"),
                            learned_fp: Some(fp_hex),
                            last_addr: Some(target_str),
                        };
                    }
                }
            }
            cmd = cmds.recv() => {
                let Some(cmd) = cmd else { return LoopOutcome::UserQuit };
                match cmd {
                    NetCmd::Quit => {
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::Bye(pb::Bye { reason: "user".into() }))).await;
                        conn.close(0u32.into(), b"bye");
                        return LoopOutcome::UserQuit;
                    }
                    NetCmd::Control(m) => {
                        if let Some(Msg::SetMode(ref sm)) = m.msg {
                            cfg.mode = if sm.mode == pb::StreamMode::Game as i32 {
                                "game".into()
                            } else {
                                "office".into()
                            };
                        }
                        if let Err(e) = write_msg(&mut ctl_tx, &m).await {
                            return LoopOutcome::Dropped { err: e.into(), learned_fp: Some(fp_hex), last_addr: Some(target_str) };
                        }
                    }
                    NetCmd::SwitchDisplay { slot, display_id } => {
                        if slot == 0 {
                            cfg.display = display_id;
                        }
                        let req = build_start_stream(cfg, slot, display_id);
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::StartStream(req))).await;
                    }
                    NetCmd::StopStream(slot) => {
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::StopStream(pb::StopStream { slot }))).await;
                    }
                    NetCmd::SetDisplaySetup {
                        vd_count,
                        physical_off,
                        block_input,
                        vd_width,
                        vd_height,
                        scale_percent,
                    } => {
                        cfg.vd_count = vd_count.min(4);
                        cfg.physical_off = physical_off && cfg.vd_count > 0;
                        cfg.block_input = block_input;
                        if vd_width > 0 {
                            cfg.vd_width = vd_width;
                        }
                        if vd_height > 0 {
                            cfg.vd_height = vd_height;
                        }
                        cfg.vd_scale_percent = scale_percent;
                        let target_disp = if cfg.vd_count > 0 { 0 } else { cfg.display };
                        let req = build_start_stream(cfg, 0, target_disp);
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::StartStream(req))).await;
                    }
                    NetCmd::SetBitratePolicy(policy) => {
                        cfg.bitrate_policy = policy;
                        let req = build_start_stream(cfg, 0, cfg.display);
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::StartStream(req))).await;
                    }
                    NetCmd::SetTransport(transport) => {
                        if cfg.transport != transport {
                            cfg.transport = transport;
                            conn.close(0u32.into(), b"switch_transport");
                            return LoopOutcome::SwitchTransport {
                                learned_fp: Some(fp_hex),
                                last_addr: Some(target_str),
                            };
                        }
                    }
                    NetCmd::ClientStats {
                        decode_ms_p50,
                        render_ms_p50,
                        frames_dropped,
                        fps,
                    } => {
                        let ds = shared.take_dgram_stats();
                        let _ = write_msg(
                            &mut ctl_tx,
                            &ctl(Msg::ClientStats(pb::ClientStats {
                                decode_ms_p50,
                                render_ms_p50,
                                frames_dropped,
                                fps,
                                video_shards_received: ds.shards_received,
                                video_shards_lost: ds.shards_lost,
                                video_frames_recovered: ds.frames_recovered,
                                video_frames_lost: ds.frames_lost,
                            })),
                        )
                        .await;
                    }
                    NetCmd::Input(ev) => {
                        let _ = write_msg(&mut input_tx, &ev).await;
                    }
                    NetCmd::Mic(dg) => {
                        let _ = conn.send_datagram(dg.into());
                    }
                    NetCmd::SetShares(shares) => {
                        let list: Vec<pb::SharedFolder> = shares
                            .0
                            .iter()
                            .map(|e| pb::SharedFolder {
                                name: e.name.clone(),
                                read_only: e.read_only,
                            })
                            .collect();
                        *shared.shares.lock().unwrap() = Arc::new(shares);
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::SharedFolders(pb::SharedFolders { folders: list }))).await;
                    }
                    NetCmd::CancelTransfer(id) => {
                        file_link.cancels().cancel(id);
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::FileCancel(pb::FileCancel { transfer_id: id }))).await;
                    }
                    NetCmd::RequestFiles { transfer_id, for_paste } => {
                        let purpose = if for_paste {
                            pb::FilePurpose::Clipboard as i32
                        } else {
                            pb::FilePurpose::Unspecified as i32
                        };
                        let _ = write_msg(
                            &mut ctl_tx,
                            &ctl(Msg::FileRequest(pb::FileRequest { transfer_id, purpose })),
                        )
                        .await;
                    }
                    NetCmd::SendImage(dib) => {
                        let fl = file_link.clone();
                        let tid = shared.alloc_transfer_id();
                        tokio::spawn(async move {
                            let hdr = pb::FileHeader {
                                transfer_id: tid,
                                name: "clipboard.dib".into(),
                                size: dib.len() as u64,
                                purpose: pb::FilePurpose::ClipboardImage as i32,
                                index: 0,
                                count: 1,
                                path: String::new(),
                            };
                            let _ = fl.send_bytes(hdr, &dib).await;
                        });
                    }
                    NetCmd::SendFiles(paths) => {
                        let fl = file_link.clone();
                        let sh = shared.clone();
                        let tid = shared.alloc_transfer_id();
                        tokio::spawn(async move {
                            let items = files::expand(&paths);
                            let file_items: Vec<_> = items.into_iter().filter(|i| !i.is_dir).collect();
                            let count = file_items.len() as u32;
                            for (idx, item) in file_items.into_iter().enumerate() {
                                let name = item.abs.file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "file".into());
                                let total = item.size;
                                let hdr = pb::FileHeader {
                                    transfer_id: tid,
                                    name: name.clone(),
                                    size: total,
                                    purpose: pb::FilePurpose::Save as i32,
                                    index: idx as u32,
                                    count,
                                    path: item.rel,
                                };
                                let mut done: u64 = 0;
                                let mut last_emit = std::time::Instant::now() - Duration::from_secs(1);
                                let sh_p = sh.clone();
                                let name_p = name.clone();
                                let ok = fl
                                    .send_file(hdr, &item.abs, None, |n| {
                                        done = done.saturating_add(n);
                                        if last_emit.elapsed() >= Duration::from_millis(120) {
                                            last_emit = std::time::Instant::now();
                                            sh_p.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "send",
                                                "name": name_p,
                                                "done": done,
                                                "total": total,
                                                "finished": false,
                                                "ok": true,
                                            }));
                                        }
                                    })
                                    .await
                                    .is_ok();
                                sh.emit(json!({
                                    "type": "file_progress",
                                    "transfer_id": tid,
                                    "direction": "send",
                                    "name": name,
                                    "done": if ok { total } else { done },
                                    "total": total,
                                    "finished": true,
                                    "ok": ok,
                                }));
                                sh.emit(json!({ "type": "file_sent", "transfer_id": tid, "name": name, "ok": ok }));
                            }
                        });
                    }
                    NetCmd::OfferFiles(paths) => {
                        let items = files::expand(&paths);
                        if !items.is_empty() {
                            let tid = shared.alloc_transfer_id();
                            let entries = items
                                .iter()
                                .map(|i| pb::FileEntry {
                                    name: i.abs.file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default(),
                                    size: i.size,
                                    path: i.rel.clone(),
                                    is_dir: i.is_dir,
                                })
                                .collect();
                            shared.pending_offers.lock().unwrap().insert(tid, items);
                            let _ = write_msg(&mut ctl_tx, &ctl(Msg::FileOffer(pb::FileOffer { transfer_id: tid, files: entries }))).await;
                        }
                    }
                }
            }
        }
    }
}

fn handle_control_msg(
    msg: pb::ControlMsg,
    shared: &Arc<Shared>,
    cfg: &StartConfig,
    file_link: &Arc<files::FileLink>,
    identity: &Identity,
    server_fp: Fingerprint,
    remote_addr: SocketAddr,
    downloads_dir: &PathBuf,
) {
    let Some(m) = msg.msg else { return };
    match m {
        Msg::SessionInfo(info) => {
            let displays: Vec<serde_json::Value> = info
                .displays
                .iter()
                .map(|d| {
                    json!({
                        "id": d.id,
                        "name": d.name,
                        "width": d.width,
                        "height": d.height,
                        "refresh_hz": d.refresh_hz,
                        "primary": d.primary,
                        "hdr": d.hdr,
                        "is_virtual": d.is_virtual,
                        "virtual_index": d.virtual_index,
                    })
                })
                .collect();
            shared.emit(json!({
                "type": "session_info",
                "host_name": info.host_name,
                "displays": displays,
                "virtual_display_available": info.virtual_display_available,
                "mic_device": info.mic_device,
                "gamepad_available": info.gamepad_available,
                "usb_available": info.usb_available,
            }));
            shared.control(Msg::StartStream(build_start_stream(cfg, 0, cfg.display)));
            if cfg.multi_window && info.displays.len() > 1 {
                for (idx, d) in info.displays.iter().skip(1).enumerate() {
                    let slot = (idx + 1) as u32;
                    shared.control(Msg::StartStream(build_start_stream(cfg, slot, d.id)));
                }
            }
        }
        Msg::DisplayChanged(ch) => {
            let displays: Vec<serde_json::Value> = ch
                .displays
                .iter()
                .map(|d| {
                    json!({
                        "id": d.id,
                        "name": d.name,
                        "width": d.width,
                        "height": d.height,
                        "refresh_hz": d.refresh_hz,
                        "primary": d.primary,
                        "hdr": d.hdr,
                        "is_virtual": d.is_virtual,
                        "virtual_index": d.virtual_index,
                    })
                })
                .collect();
            shared.emit(json!({ "type": "display_changed", "displays": displays }));
        }
        Msg::StreamStarted(st) => {
            let c = st.config.unwrap_or_default();
            shared.set_slot_hdr(st.slot, c.hdr);
            shared.emit(json!({
                "type": "stream_started",
                "slot": st.slot,
                "display_id": st.display_id,
                "width": c.width,
                "height": c.height,
                "source_width": st.source_width,
                "source_height": st.source_height,
                "fps": c.fps,
                "bitrate_kbps": c.bitrate_kbps,
                "mode": c.mode,
                "hdr": c.hdr,
                "hdr_tonemapped": st.hdr_tonemapped,
                "codec": c.codec,
                "chroma": c.chroma,
                "encoder_name": st.encoder_name,
            }));
        }
        Msg::StreamError(e) => {
            shared.emit(json!({ "type": "stream_error", "slot": e.slot, "message": e.message }));
        }
        Msg::Pong(p) => {
            let rtt_ms = now_us().saturating_sub(p.t_us) as f64 / 1000.0;
            shared.emit(json!({ "type": "pong", "rtt_ms": rtt_ms }));
        }
        Msg::ClipboardText(c) => {
            shared.emit(json!({ "type": "clipboard_text", "text": c.text }));
        }
        Msg::SessionRole(r) => {
            shared.emit(json!({
                "type": "session_role",
                "controlling": r.controlling,
                "controller": r.controller,
                "viewers": r.viewers,
            }));
        }
        Msg::ServerStats(s) => {
            shared.emit(json!({
                "type": "server_stats",
                "slot": s.slot,
                "fps": s.fps,
                "bitrate_kbps": s.bitrate_kbps,
                "target_kbps": s.target_kbps,
                "bitrate_note": s.bitrate_note,
                "encode_ms_p50": s.encode_ms_p50,
                "encode_ms_p99": s.encode_ms_p99,
                "capture_ms_p50": s.capture_ms_p50,
                "fec_percent": s.fec_percent,
                "path_rtt_ms": s.path_rtt_ms,
                "path_loss_pct": s.path_loss_pct,
                "capture_note": s.capture_note,
            }));
        }
        Msg::GamepadRumble(r) => {
            shared.emit(json!({
                "type": "gamepad_rumble",
                "index": r.index,
                "large_motor": r.large_motor,
                "small_motor": r.small_motor,
            }));
        }
        Msg::FileOffer(o) => {
            let files: Vec<_> = o
                .files
                .iter()
                .map(|f| json!({ "name": f.name, "size": f.size, "path": f.path, "is_dir": f.is_dir }))
                .collect();
            shared.emit(json!({ "type": "file_offer", "transfer_id": o.transfer_id, "files": files }));
        }
        Msg::FileRequest(req) => {
            if let Some(items) = shared.pending_offers.lock().unwrap().get(&req.transfer_id).cloned() {
                let fl = file_link.clone();
                let tid = req.transfer_id;
                let purpose = if req.purpose == pb::FilePurpose::Clipboard as i32 {
                    pb::FilePurpose::Clipboard as i32
                } else {
                    pb::FilePurpose::Save as i32
                };
                tokio::spawn(async move {
                    let file_items: Vec<_> = items.into_iter().filter(|i| !i.is_dir).collect();
                    let count = file_items.len() as u32;
                    for (idx, item) in file_items.into_iter().enumerate() {
                        let name = item.abs.file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "file".into());
                        let hdr = pb::FileHeader {
                            transfer_id: tid,
                            name,
                            size: item.size,
                            purpose,
                            index: idx as u32,
                            count,
                            path: item.rel,
                        };
                        let _ = fl.send_file(hdr, &item.abs, None, |_| {}).await;
                    }
                });
            }
        }
        Msg::FileChannel(fc) => {
            if fc.token.len() == 32 {
                let id = identity.clone();
                let fl = file_link.clone();
                let sh = shared.clone();
                let dl_dir = downloads_dir.clone();
                let token = fc.token;
                tokio::spawn(async move {
                    let fl_cb = fl.clone();
                    let on_file: nya_transport::filechan::OnFile = Arc::new(move |hdr, mut reader| {
                        let sh = sh.clone();
                        let fl_in = fl_cb.clone();
                        let dl_dir = dl_dir.clone();
                        tokio::spawn(async move {
                            let purpose = pb::FilePurpose::try_from(hdr.purpose).unwrap_or(pb::FilePurpose::Save);
                            let flag = fl_in.cancels().flag(hdr.transfer_id);
                            let mut crx = files::Cancellable::new(&mut reader, flag);
                            match purpose {
                                pb::FilePurpose::ClipboardImage => {
                                    if let Ok(bytes) = files::receive_to_vec(&mut crx, &hdr, files::MAX_IMAGE_BYTES).await {
                                        let b64 = base64::Engine::encode(&base64::engine::general_purpose::STANDARD, &bytes);
                                        sh.emit(json!({ "type": "clipboard_image", "dib_b64": b64 }));
                                    }
                                }
                                pb::FilePurpose::Print => {
                                    let print_dir = dl_dir.join("打印");
                                    if let Ok(saved) = files::receive_to_dir(&mut crx, &hdr, &print_dir, |_| {}).await {
                                        sh.emit(json!({
                                            "type": "print_pdf",
                                            "path": saved.to_string_lossy(),
                                            "name": hdr.name,
                                        }));
                                    }
                                }
                                _ => {
                                    let mut done: u64 = 0;
                                    let total = hdr.size;
                                    let tid = hdr.transfer_id;
                                    let name = hdr.name.clone();
                                    let mut last_emit = std::time::Instant::now() - Duration::from_secs(1);
                                    let sh_p = sh.clone();
                                    let res = files::receive_to_dir(&mut crx, &hdr, &dl_dir, |n| {
                                        done = done.saturating_add(n);
                                        if last_emit.elapsed() >= Duration::from_millis(120) {
                                            last_emit = std::time::Instant::now();
                                            sh_p.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "recv",
                                                "name": name,
                                                "done": done,
                                                "total": total,
                                                "finished": false,
                                                "ok": true,
                                            }));
                                        }
                                    }).await;
                                    match res {
                                        Ok(saved) => {
                                            sh.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "recv",
                                                "name": hdr.name,
                                                "done": total,
                                                "total": total,
                                                "finished": true,
                                                "ok": true,
                                            }));
                                            sh.emit(json!({
                                                "type": "file_received",
                                                "transfer_id": hdr.transfer_id,
                                                "path": saved.to_string_lossy(),
                                                "name": hdr.name,
                                                "purpose": hdr.purpose,
                                            }));
                                        }
                                        Err(_) => {
                                            sh.emit(json!({
                                                "type": "file_progress",
                                                "transfer_id": tid,
                                                "direction": "recv",
                                                "name": hdr.name,
                                                "done": done,
                                                "total": total,
                                                "finished": true,
                                                "ok": false,
                                            }));
                                        }
                                    }
                                }
                            }
                        });
                    });
                    if let Ok(ch) = nya_transport::filechan::connect(remote_addr, &id, server_fp, &token, on_file).await {
                        fl.set_tcp(Some(ch));
                    }
                });
            }
        }
        Msg::FileCancel(c) => {
            file_link.cancels().cancel(c.transfer_id);
        }
        Msg::FolderMountStatus(s) => {
            shared.emit(json!({
                "type": "folder_mount_status",
                "mounted": s.mounted,
                "mount_point": s.mount_point,
                "message": s.message,
            }));
        }
        Msg::Bye(b) => {
            shared.emit(json!({ "type": "bye", "reason": b.reason }));
        }
        _ => {}
    }
}
