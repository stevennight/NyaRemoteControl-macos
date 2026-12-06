use std::time::Duration;

use nya_macos_core::config::ClientConfig;
use nya_macos_core::launcher::AppController;
use nya_macos_core::session::{Next, Session, StartConfig};
use nya_proto::frame::{frame_flags, stream_type, VideoFrameHeader};
use nya_proto::framing::{expect_msg, read_msg, write_msg, write_varint};
use nya_proto::pb::{self, control_msg::Msg, Feature};
use nya_proto::{MAX_MESSAGE_LEN, PROTO_MAJOR, PROTO_MINOR};
use nya_transport::endpoint::server_endpoint;
use nya_transport::identity::{peer_fingerprint, Identity};
use nya_transport::pairing::{self, PairingKey, Transcript};
use serde_json::json;

#[test]
fn launcher_config_and_swap_cmd_ctrl_roundtrip() {
    let dir = std::env::temp_dir().join(format!("nya-mac-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let app = AppController::new(dir.clone(), "Apple VideoToolbox (HEVC/H264)".into());

    let state = app.call("state", json!(null)).unwrap();
    assert_eq!(state["platform"], "macos");
    assert_eq!(state["defaults"]["swap_cmd_ctrl"], false);

    let state = app
        .call("add_host", json!({ "address": "100.64.0.2", "name": "Home PC" }))
        .unwrap();
    assert_eq!(state["hosts"].as_array().unwrap().len(), 1);

    let mut defaults = state["defaults"].clone();
    defaults["swap_cmd_ctrl"] = json!(true);
    let state = app
        .call(
            "save_defaults",
            json!({ "defaults": defaults, "address": "100.64.0.2" }),
        )
        .unwrap();
    assert_eq!(state["hosts"][0]["settings"]["swap_cmd_ctrl"], true);

    let reloaded = ClientConfig::load(&dir).unwrap();
    assert_eq!(reloaded.hosts.len(), 1);
    assert_eq!(reloaded.hosts[0].settings.as_ref().unwrap().swap_cmd_ctrl, true);

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn quic_loopback_pairing_video_and_clipboard() {
    let dir = std::env::temp_dir().join(format!("nya-mac-loopback-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let server_id = Identity::generate().unwrap();
    let pairing_key = PairingKey::generate();
    let code = pairing_key.to_code();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let (addr, server_handle) = rt.block_on(async {
        let ep = server_endpoint("127.0.0.1:0".parse().unwrap(), &server_id).unwrap();
        let addr = ep.local_addr().unwrap();
        let server_fp = server_id.fingerprint();
        let h = tokio::spawn(async move {
            let conn = ep.accept().await.unwrap().await.unwrap();
            let client_fp = peer_fingerprint(&conn).unwrap();
            let (mut ctl_tx, mut ctl_rx) = conn.accept_bi().await.unwrap();
            let hello: pb::Hello = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            assert_eq!(hello.proto_major, PROTO_MAJOR);

            let welcome = pb::Welcome {
                proto_major: PROTO_MAJOR,
                proto_minor: PROTO_MINOR,
                server_name: "TestWinHost".into(),
                server_version: "0.7.0".into(),
                features: vec![
                    Feature::MultiStream as u32,
                    Feature::ClipboardText as u32,
                    Feature::Hdr as u32,
                ],
                needs_pairing: true,
            };
            write_msg(
                &mut ctl_tx,
                &pb::HelloReply {
                    reply: Some(pb::hello_reply::Reply::Welcome(welcome)),
                },
            )
            .await
            .unwrap();

            let server_nonce = pairing::nonce();
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthChallenge(pb::AuthChallenge {
                        server_nonce: server_nonce.to_vec(),
                    })),
                },
            )
            .await
            .unwrap();

            let resp: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            let auth = match resp.msg {
                Some(Msg::AuthResponse(r)) => r,
                _ => panic!("expected AuthResponse"),
            };
            let transcript = Transcript {
                server_nonce: &server_nonce,
                client_nonce: &auth.client_nonce,
                server_fp,
                client_fp,
            };
            assert!(transcript.verify_client(&pairing_key, &auth.mac));
            let server_mac = transcript.server_mac(&pairing_key);
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthResult(pb::AuthResult {
                        ok: true,
                        message: String::new(),
                        server_mac,
                    })),
                },
            )
            .await
            .unwrap();

            // Read ClientCaps
            let caps: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            assert!(matches!(caps.msg, Some(Msg::ClientCaps(_))));

            // Send one keyframe on slot 0
            let mut vtx = conn.open_uni().await.unwrap();
            write_varint(&mut vtx, stream_type::VIDEO).await.unwrap();
            write_varint(&mut vtx, 1).await.unwrap(); // stream_id
            write_varint(&mut vtx, 0).await.unwrap(); // slot
            let hdr = VideoFrameHeader {
                flags: frame_flags::KEYFRAME,
                frame_id: 1,
                capture_ts_us: 123456,
                width: 1920,
                height: 1080,
                codec: pb::Codec::Hevc as u8,
                chroma: pb::Chroma::Yuv444 as u8,
            };
            let mut frame_bytes = Vec::new();
            hdr.write(&mut frame_bytes);
            frame_bytes.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x40, 0x01]);
            let len = (frame_bytes.len() as u32).to_le_bytes();
            vtx.write_all(&len).await.unwrap();
            vtx.write_all(&frame_bytes).await.unwrap();

            // Send clipboard text
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::ClipboardText(pb::ClipboardText {
                        text: "hello from host".into(),
                    })),
                },
            )
            .await
            .unwrap();

            // Wait for Bye or drop (ignore Ping/ClientStats)
            while let Ok(Some(m)) = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN).await {
                if matches!(m.msg, Some(Msg::Bye(_))) {
                    break;
                }
            }
        });
        (addr, h)
    });

    let cfg = StartConfig {
        address: addr.to_string(),
        pairing_code: code,
        ..Default::default()
    };
    let session = Session::start(&dir, cfg).unwrap();

    // Expect connected + clipboard_text events
    let mut got_connected = false;
    let mut got_clip = false;
    for _ in 0..10 {
        if let Next::Item(ev) = session.poll_event(Duration::from_secs(2)) {
            if ev["type"] == "connected" {
                assert_eq!(ev["server_name"], "TestWinHost");
                got_connected = true;
            }
            if ev["type"] == "clipboard_text" {
                assert_eq!(ev["text"], "hello from host");
                got_clip = true;
            }
            if got_connected && got_clip {
                break;
            }
        }
    }
    assert!(got_connected, "did not receive connected event");
    assert!(got_clip, "did not receive clipboard_text event");

    // Expect keyframe
    match session.next_video(Duration::from_secs(2)) {
        Next::Item(v) => {
            assert_eq!(v.slot, 0);
            assert_eq!(v.header.width, 1920);
            assert_eq!(v.header.height, 1080);
            assert_eq!(v.payload(), &[0x00, 0x00, 0x00, 0x01, 0x40, 0x01]);
        }
        _ => panic!("expected video keyframe"),
    }

    session.stop();
    let _ = rt.block_on(server_handle);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn quic_over_tcp_loopback_connects_and_streams() {
    use tokio::io::AsyncReadExt;

    let dir = std::env::temp_dir().join(format!("nya-mac-tcp-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let server_id = Identity::generate().unwrap();
    let server_fp = server_id.fingerprint();
    let pairing_key = PairingKey::generate();
    let code = pairing_key.to_code();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let (addr, server_handle) = rt.block_on(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let socket = nya_transport::tcptunnel::TunnelSocket::new(addr);
        let ep = nya_transport::tcptunnel::server_endpoint(socket.clone(), &server_id).unwrap();

        let sock_accept = socket.clone();
        tokio::spawn(async move {
            if let Ok((mut tcp, peer)) = listener.accept().await {
                let mut pre = [0u8; 8];
                if tcp.read_exact(&mut pre).await.is_ok() && &pre == nya_transport::tcptunnel::PREAMBLE {
                    sock_accept.add(tcp, peer);
                }
            }
        });

        let h = tokio::spawn(async move {
            let conn = ep.accept().await.unwrap().await.unwrap();
            let client_fp = peer_fingerprint(&conn).unwrap();
            let (mut ctl_tx, mut ctl_rx) = conn.accept_bi().await.unwrap();
            let _hello: pb::Hello = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            write_msg(
                &mut ctl_tx,
                &pb::HelloReply {
                    reply: Some(pb::hello_reply::Reply::Welcome(pb::Welcome {
                        proto_major: PROTO_MAJOR,
                        proto_minor: PROTO_MINOR,
                        server_name: "TcpHost".into(),
                        server_version: "0.7.0".into(),
                        features: vec![Feature::ClipboardText as u32],
                        needs_pairing: true,
                    })),
                },
            )
            .await
            .unwrap();

            let server_nonce = pairing::nonce();
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthChallenge(pb::AuthChallenge {
                        server_nonce: server_nonce.to_vec(),
                    })),
                },
            )
            .await
            .unwrap();
            let resp: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            let auth = match resp.msg {
                Some(Msg::AuthResponse(r)) => r,
                _ => panic!("expected AuthResponse"),
            };
            let tr = Transcript {
                server_nonce: &server_nonce,
                client_nonce: &auth.client_nonce,
                server_fp,
                client_fp,
            };
            assert!(tr.verify_client(&pairing_key, &auth.mac));
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthResult(pb::AuthResult {
                        ok: true,
                        message: String::new(),
                        server_mac: tr.server_mac(&pairing_key),
                    })),
                },
            )
            .await
            .unwrap();
            let _ = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN).await;
        });
        (addr, h)
    });

    let cfg = StartConfig {
        address: addr.to_string(),
        pairing_code: code,
        transport: "tcp".into(),
        ..Default::default()
    };
    let session = Session::start(&dir, cfg).unwrap();
    let mut connected_tcp = false;
    for _ in 0..10 {
        if let Next::Item(ev) = session.poll_event(Duration::from_secs(2)) {
            if ev["type"] == "connected" {
                assert_eq!(ev["server_name"], "TcpHost");
                assert_eq!(ev["transport"], "tcp");
                connected_tcp = true;
                break;
            }
        }
    }
    assert!(connected_tcp, "did not connect over QUIC-over-TCP");
    session.stop();
    let _ = rt.block_on(server_handle);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn quic_loopback_clipboard_image_and_file_transfer() {
    let dir = std::env::temp_dir().join(format!("nya-mac-files-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let server_id = Identity::generate().unwrap();
    let server_fp = server_id.fingerprint();
    let pairing_key = PairingKey::generate();
    let code = pairing_key.to_code();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let (addr, server_handle) = rt.block_on(async {
        let ep = server_endpoint("127.0.0.1:0".parse().unwrap(), &server_id).unwrap();
        let addr = ep.local_addr().unwrap();
        let h = tokio::spawn(async move {
            let conn = ep.accept().await.unwrap().await.unwrap();
            let client_fp = peer_fingerprint(&conn).unwrap();
            let (mut ctl_tx, mut ctl_rx) = conn.accept_bi().await.unwrap();
            let _hello: pb::Hello = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            write_msg(
                &mut ctl_tx,
                &pb::HelloReply {
                    reply: Some(pb::hello_reply::Reply::Welcome(pb::Welcome {
                        proto_major: PROTO_MAJOR,
                        proto_minor: PROTO_MINOR,
                        server_name: "FileHost".into(),
                        server_version: "0.7.0".into(),
                        features: vec![
                            Feature::FileTransfer as u32,
                            Feature::ClipboardImage as u32,
                        ],
                        needs_pairing: true,
                    })),
                },
            )
            .await
            .unwrap();

            let server_nonce = pairing::nonce();
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthChallenge(pb::AuthChallenge {
                        server_nonce: server_nonce.to_vec(),
                    })),
                },
            )
            .await
            .unwrap();
            let resp: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            let auth = match resp.msg {
                Some(Msg::AuthResponse(r)) => r,
                _ => panic!("expected AuthResponse"),
            };
            let tr = Transcript {
                server_nonce: &server_nonce,
                client_nonce: &auth.client_nonce,
                server_fp,
                client_fp,
            };
            assert!(tr.verify_client(&pairing_key, &auth.mac));
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthResult(pb::AuthResult {
                        ok: true,
                        message: String::new(),
                        server_mac: tr.server_mac(&pairing_key),
                    })),
                },
            )
            .await
            .unwrap();

            // Send a small clipboard DIB image from host to client.
            let dib = vec![40u8, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 32, 0];
            let hdr = pb::FileHeader {
                transfer_id: 99,
                name: "clip.dib".into(),
                size: dib.len() as u64,
                purpose: pb::FilePurpose::ClipboardImage as i32,
                index: 0,
                count: 1,
                path: String::new(),
            };
            nya_transport::files::send_bytes(&conn, hdr, &dib).await.unwrap();

            let _ = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN).await;
        });
        (addr, h)
    });

    let cfg = StartConfig {
        address: addr.to_string(),
        pairing_code: code,
        ..Default::default()
    };
    let session = Session::start(&dir, cfg).unwrap();
    let mut got_img = false;
    for _ in 0..10 {
        if let Next::Item(ev) = session.poll_event(Duration::from_secs(2)) {
            if ev["type"] == "clipboard_image" {
                assert!(ev["dib_b64"].as_str().is_some_and(|s| !s.is_empty()));
                got_img = true;
                break;
            }
        }
    }
    assert!(got_img, "did not receive clipboard_image event");
    session.stop();
    let _ = rt.block_on(server_handle);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn quic_loopback_session_info_and_runtime_display_setup() {
    let dir = std::env::temp_dir().join(format!("nya-mac-vd-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let server_id = Identity::generate().unwrap();
    let server_fp = server_id.fingerprint();
    let pairing_key = PairingKey::generate();
    let code = pairing_key.to_code();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let (addr, server_handle) = rt.block_on(async {
        let ep = server_endpoint("127.0.0.1:0".parse().unwrap(), &server_id).unwrap();
        let addr = ep.local_addr().unwrap();
        let h = tokio::spawn(async move {
            let conn = ep.accept().await.unwrap().await.unwrap();
            let client_fp = peer_fingerprint(&conn).unwrap();
            let (mut ctl_tx, mut ctl_rx) = conn.accept_bi().await.unwrap();
            let _hello: pb::Hello = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            write_msg(
                &mut ctl_tx,
                &pb::HelloReply {
                    reply: Some(pb::hello_reply::Reply::Welcome(pb::Welcome {
                        proto_major: PROTO_MAJOR,
                        proto_minor: PROTO_MINOR,
                        server_name: "4080s".into(),
                        server_version: "0.7.0".into(),
                        features: vec![
                            Feature::VirtualDisplay as u32,
                            Feature::MultiStream as u32,
                            Feature::Microphone as u32,
                        ],
                        needs_pairing: true,
                    })),
                },
            )
            .await
            .unwrap();

            let server_nonce = pairing::nonce();
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthChallenge(pb::AuthChallenge {
                        server_nonce: server_nonce.to_vec(),
                    })),
                },
            )
            .await
            .unwrap();
            let resp: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();
            let auth = match resp.msg {
                Some(Msg::AuthResponse(r)) => r,
                _ => panic!("expected AuthResponse"),
            };
            let tr = Transcript {
                server_nonce: &server_nonce,
                client_nonce: &auth.client_nonce,
                server_fp,
                client_fp,
            };
            assert!(tr.verify_client(&pairing_key, &auth.mac));
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::AuthResult(pb::AuthResult {
                        ok: true,
                        message: String::new(),
                        server_mac: tr.server_mac(&pairing_key),
                    })),
                },
            )
            .await
            .unwrap();

            // Read ClientCaps
            let _caps: pb::ControlMsg = expect_msg(&mut ctl_rx, MAX_MESSAGE_LEN).await.unwrap();

            // Send SessionInfo with virtual display & mic device
            write_msg(
                &mut ctl_tx,
                &pb::ControlMsg {
                    msg: Some(Msg::SessionInfo(pb::SessionInfo {
                        host_name: "4080s".into(),
                        displays: vec![pb::DisplayInfo {
                            id: 1,
                            name: "DP-1".into(),
                            width: 3840,
                            height: 2160,
                            x: 0,
                            y: 0,
                            refresh_hz: 144,
                            primary: true,
                            gpu_index: 0,
                            is_virtual: false,
                            hdr: true,
                            virtual_index: 0,
                        }],
                        gpus: vec![],
                        mic_device: "CABLE Input".into(),
                        usb_available: false,
                        gamepad_available: true,
                        virtual_display_available: true,
                    })),
                },
            )
            .await
            .unwrap();

            // Wait for StartStream messages until we see DisplaySetup + Quality policy
            let mut saw_vd = false;
            let mut saw_quality = false;
            while let Ok(Some(m)) = read_msg::<pb::ControlMsg, _>(&mut ctl_rx, MAX_MESSAGE_LEN).await {
                if let Some(Msg::StartStream(st)) = m.msg {
                    if let Some(ds) = st.display_setup {
                        if ds.virtual_screens.len() == 1
                            && ds.physical_off
                            && ds.block_local_input
                            && ds.virtual_screens[0].width == 2560
                            && ds.virtual_screens[0].height == 1600
                        {
                            saw_vd = true;
                        }
                    }
                    if let Some(c) = st.config {
                        if c.bitrate_policy == pb::BitratePolicy::Quality as i32 {
                            saw_quality = true;
                        }
                    }
                    if saw_vd && saw_quality {
                        break;
                    }
                }
            }
            assert!(saw_vd, "host did not receive DisplaySetup StartStream");
            assert!(saw_quality, "host did not receive Quality bitrate_policy StartStream");
        });
        (addr, h)
    });

    let cfg = StartConfig {
        address: addr.to_string(),
        pairing_code: code,
        ..Default::default()
    };
    let session = Session::start(&dir, cfg).unwrap();

    let mut got_info = false;
    for _ in 0..10 {
        if let Next::Item(ev) = session.poll_event(Duration::from_secs(2)) {
            if ev["type"] == "session_info" {
                assert_eq!(ev["host_name"], "4080s");
                assert_eq!(ev["virtual_display_available"], true);
                assert_eq!(ev["mic_device"], "CABLE Input");
                assert_eq!(ev["gamepad_available"], true);
                assert_eq!(ev["displays"][0]["refresh_hz"], 144);
                got_info = true;
                break;
            }
        }
    }
    assert!(got_info, "did not receive session_info event");

    let _ = session.shared.cmds.send(nya_macos_core::session::NetCmd::SetDisplaySetup {
        vd_count: 1,
        physical_off: true,
        block_input: true,
        vd_width: 2560,
        vd_height: 1600,
        scale_percent: 150,
    });
    let _ = session
        .shared
        .cmds
        .send(nya_macos_core::session::NetCmd::SetBitratePolicy("quality".into()));

    rt.block_on(server_handle).unwrap();
    session.stop();
    let _ = std::fs::remove_dir_all(&dir);
}
