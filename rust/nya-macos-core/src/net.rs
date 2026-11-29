//! QUIC/TCP session loop: handshake, pairing, video streams/datagrams,
//! audio/mic datagrams, input stream, cursor stream, clipboard & shared folders.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{anyhow, bail, Context, Result};
use nya_proto::frame::{datagram_type, stream_type};
use nya_proto::framing::{expect_msg, read_msg, read_varint, write_msg, write_varint};
use nya_proto::pb::{self, control_msg::Msg, Feature};
use nya_proto::{
    DEFAULT_PORT, MAX_MESSAGE_LEN, MAX_VIDEO_FRAME_LEN, MIN_PROTO_MAJOR, PROTO_MAJOR, PROTO_MINOR,
};
use nya_transport::endpoint::{client_endpoint, connect, resolve};
use nya_transport::identity::{peer_fingerprint, Fingerprint, Identity};
use nya_transport::pairing::{self, PairingKey, Transcript};
use nya_transport::videodgram;
use serde_json::json;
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

pub async fn run(
    _data_dir: PathBuf,
    identity: Identity,
    cfg: StartConfig,
    shared: Arc<Shared>,
    mut cmds: mpsc::UnboundedReceiver<NetCmd>,
) {
    if let Err(e) = run_once(&identity, &cfg, &shared, &mut cmds).await {
        tracing::warn!("session ended with error: {e:#}");
        shared.emit(json!({ "type": "disconnected", "reason": format!("{e:#}") }));
    } else {
        shared.emit(json!({ "type": "disconnected", "reason": "" }));
    }
}

async fn run_once(
    identity: &Identity,
    cfg: &StartConfig,
    shared: &Arc<Shared>,
    cmds: &mut mpsc::UnboundedReceiver<NetCmd>,
) -> Result<()> {
    let mut candidates: Vec<String> = Vec::new();
    if !cfg.addresses.is_empty() {
        candidates.extend(cfg.addresses.iter().cloned());
    }
    if !cfg.address.is_empty() && !candidates.contains(&cfg.address) {
        candidates.insert(0, cfg.address.clone());
    }
    if candidates.is_empty() {
        bail!("未指定被控端地址");
    }

    let label = candidates[0].clone();
    shared.emit(json!({ "type": "connecting", "address": label }));
    let pinned = if cfg.fingerprint.is_empty() {
        None
    } else {
        Some(Fingerprint::from_hex(&cfg.fingerprint).context("invalid pinned fingerprint")?)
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
        let endpoint = match client_endpoint(addr) {
            Ok(ep) => ep,
            Err(e) => {
                last_err = e;
                continue;
            }
        };
        match tokio::time::timeout(
            std::time::Duration::from_secs(6),
            connect(&endpoint, addr, identity, pinned),
        )
        .await
        {
            Ok(Ok(c)) => {
                connected_pair = Some((target_str.clone(), endpoint, c));
                break;
            }
            Ok(Err(e)) => last_err = e,
            Err(_) => last_err = anyhow!("连接 {target_str} 超时"),
        }
    }
    let (target_str, _endpoint, conn) = connected_pair.ok_or(last_err)?;
    let server_fp = peer_fingerprint(&conn).ok_or_else(|| anyhow!("被控端未提供证书指纹"))?;
    let client_fp = identity.fingerprint();

    // Open control bi-stream and send Hello.
    let (mut ctl_tx, mut ctl_rx) = conn.open_bi().await.context("open control stream")?;
    let offered = macos_features(cfg);
    let hello = pb::Hello {
        proto_major: PROTO_MAJOR,
        proto_minor: PROTO_MINOR,
        min_proto_major: MIN_PROTO_MAJOR,
        client_name: cfg.client_name.clone(),
        client_version: env!("CARGO_PKG_VERSION").into(),
        features: offered.clone(),
    };
    write_msg(&mut ctl_tx, &hello).await?;

    let reply: pb::HelloReply = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;
    let welcome = match reply.reply {
        Some(pb::hello_reply::Reply::Welcome(w)) => w,
        Some(pb::hello_reply::Reply::Reject(r)) => {
            bail!("被控端拒绝连接：{}", r.message);
        }
        None => bail!("被控端返回空握手应答"),
    };

    let offered_set: BTreeSet<u32> = offered.into_iter().collect();
    let active_features: BTreeSet<u32> = welcome
        .features
        .iter()
        .copied()
        .filter(|f| offered_set.contains(f))
        .collect();

    if welcome.needs_pairing {
        let challenge_msg: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;
        let challenge = match challenge_msg.msg {
            Some(Msg::AuthChallenge(c)) => c,
            _ => bail!("预期配对质询消息"),
        };

        let code = if !cfg.pairing_code.is_empty() {
            cfg.pairing_code.clone()
        } else {
            shared
                .ask_pairing_code(&welcome.server_name)
                .await
                .ok_or_else(|| anyhow!("已取消配对"))?
        };
        let key = PairingKey::from_code(&code).ok_or_else(|| anyhow!("配对码格式无效"))?;
        let client_nonce = pairing::nonce();
        let transcript = Transcript {
            server_nonce: &challenge.server_nonce,
            client_nonce: &client_nonce,
            server_fp,
            client_fp,
        };
        let mac = transcript.client_mac(&key);
        write_msg(
            &mut ctl_tx,
            &ctl(Msg::AuthResponse(pb::AuthResponse {
                client_nonce: client_nonce.to_vec(),
                mac,
            })),
        )
        .await?;

        let result_msg: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await?;
        match result_msg.msg {
            Some(Msg::AuthResult(r)) if r.ok => {
                if !transcript.verify_server(&key, &r.server_mac) {
                    bail!("被控端配对证明校验失败");
                }
            }
            Some(Msg::AuthResult(r)) => bail!("配对失败：{}", r.message),
            _ => bail!("预期配对结果消息"),
        }
    } else if pinned.is_none() {
        let ok = shared
            .ask_verify_fingerprint(&welcome.server_name, &server_fp.to_hex())
            .await;
        if !ok {
            bail!("用户拒绝了未知证书指纹");
        }
    }

    shared.emit(json!({
        "type": "connected",
        "server_name": welcome.server_name,
        "server_version": welcome.server_version,
        "fingerprint": server_fp.to_hex(),
        "address": target_str,
    }));

    // Advertise ClientCaps (VideoToolbox hardware decoder capabilities).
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
    write_msg(
        &mut ctl_tx,
        &ctl(Msg::ClientCaps(pb::ClientCaps {
            decoders,
            max_width: 7680,
            max_height: 4320,
            max_fps: cfg.max_fps,
        })),
    )
    .await?;

    // Open uni input stream.
    let mut input_tx = conn.open_uni().await.context("open input stream")?;
    write_varint(&mut input_tx, stream_type::INPUT).await?;

    // Spawn incoming uni streams (video, cursor, file).
    let multi_stream = active_features.contains(&(Feature::MultiStream as u32));
    {
        let conn_u = conn.clone();
        let sh = shared.clone();
        tokio::spawn(async move {
            while let Ok(mut rx) = conn_u.accept_uni().await {
                let sh = sh.clone();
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
                        _ => {}
                    }
                });
            }
        });
    }

    // Spawn incoming bi streams (shared folders FS requests).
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

    // Spawn incoming datagrams (audio + FEC video datagrams).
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
                    datagram_type::AUDIO => {
                        sh.deliver_audio(dg.to_vec());
                    }
                    datagram_type::VIDEO => {
                        if let Some(frame) = vrx.push(&dg) {
                            sh.deliver_video(frame.slot as u32, frame.stream_id, frame.data);
                        }
                    }
                    _ => {}
                }
            }
        });
    }

    // Main control + command loop.
    let want_hdr = cfg.hdr && cfg.has_10bit;
    loop {
        tokio::select! {
            msg = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN) => {
                match msg {
                    Ok(Some(m)) => handle_control_msg(m, shared, want_hdr),
                    Ok(None) => break,
                    Err(e) => return Err(anyhow!("控制流断开：{e}")),
                }
            }
            cmd = cmds.recv() => {
                let Some(cmd) = cmd else { break };
                match cmd {
                    NetCmd::Quit => {
                        let _ = write_msg(&mut ctl_tx, &ctl(Msg::Bye(pb::Bye { reason: "user".into() }))).await;
                        conn.close(0u32.into(), b"bye");
                        break;
                    }
                    NetCmd::Control(m) => {
                        write_msg(&mut ctl_tx, &m).await?;
                    }
                    NetCmd::Input(ev) => {
                        write_msg(&mut input_tx, &ev).await?;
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
                        write_msg(&mut ctl_tx, &ctl(Msg::SharedFolders(pb::SharedFolders { folders: list }))).await?;
                    }
                    NetCmd::CancelTransfer(id) => {
                        write_msg(&mut ctl_tx, &ctl(Msg::FileCancel(pb::FileCancel { transfer_id: id }))).await?;
                    }
                    NetCmd::RequestFiles { transfer_id, for_paste } => {
                        let purpose = if for_paste {
                            pb::FilePurpose::Clipboard as i32
                        } else {
                            pb::FilePurpose::Unspecified as i32
                        };
                        write_msg(
                            &mut ctl_tx,
                            &ctl(Msg::FileRequest(pb::FileRequest { transfer_id, purpose })),
                        )
                        .await?;
                    }
                    NetCmd::SendImage(_) | NetCmd::SendFiles(_) | NetCmd::OfferFiles(_) => {}
                }
            }
        }
    }
    Ok(())
}

fn handle_control_msg(msg: pb::ControlMsg, shared: &Shared, want_hdr: bool) {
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
                        "primary": d.primary,
                        "hdr": d.hdr,
                        "is_virtual": d.is_virtual,
                    })
                })
                .collect();
            shared.emit(json!({ "type": "session_info", "displays": displays }));
            // Automatically request the primary display stream once SessionInfo arrives.
            shared.control(Msg::StartStream(pb::StartStream {
                display_id: 0,
                config: Some(pb::StreamConfig {
                    codec: pb::Codec::Unspecified as i32,
                    chroma: pb::Chroma::Unspecified as i32,
                    width: 0,
                    height: 0,
                    fps: 0,
                    bitrate_kbps: 0,
                    mode: pb::StreamMode::Office as i32,
                    bitrate_policy: pb::BitratePolicy::Unspecified as i32,
                    video_transport: pb::VideoTransport::Auto as i32,
                    hdr: want_hdr,
                }),
                encoder_preference: String::new(),
                display_setup: None,
                slot: 0,
            }));
        }
        Msg::StreamStarted(st) => {
            let c = st.config.unwrap_or_default();
            shared.set_slot_hdr(st.slot, c.hdr);
            shared.emit(json!({
                "type": "stream_started",
                "slot": st.slot,
                "width": c.width,
                "height": c.height,
                "fps": c.fps,
                "hdr": c.hdr,
                "codec": c.codec,
                "chroma": c.chroma,
            }));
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
                "encode_ms_p50": s.encode_ms_p50,
                "capture_ms_p50": s.capture_ms_p50,
                "path_rtt_ms": s.path_rtt_ms,
                "path_loss_pct": s.path_loss_pct,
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
