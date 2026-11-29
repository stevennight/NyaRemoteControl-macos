//! End-to-end integration test:
//! `nya-macos-core` Client <-> `nya-host-daemon` (QUIC + Agent Unix Socket) <-> mock HostAgent.

use std::time::Duration;

use nya_host_core::agent_tag;
use nya_host_daemon::{start_daemon, DaemonOptions};
use nya_macos_core::session::{Next, Session, StartConfig};
use nya_proto::frame::frame_flags;
use nya_proto::pb;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;

#[test]
fn client_connects_to_host_daemon_and_receives_agent_video() {
    let base = std::env::temp_dir().join(format!("nya-daemon-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let host_dir = base.join("host");
    let client_dir = base.join("client");
    let ctl_sock = base.join("ctl.sock");
    let agent_sock = base.join("agent.sock");
    std::fs::create_dir_all(&host_dir).unwrap();
    std::fs::create_dir_all(&client_dir).unwrap();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let (running, agent_task) = rt.block_on(async {
        let running = start_daemon(DaemonOptions {
            data_dir: host_dir.clone(),
            control_sock: ctl_sock.clone(),
            agent_sock: agent_sock.clone(),
            bind_override: Some("127.0.0.1:0".parse().unwrap()),
        })
        .await
        .unwrap();

        // Connect mock HostAgent to `agent_sock`, wait for START_CAPTURE, and push a keyframe.
        let asock = agent_sock.clone();
        let agent_task = tokio::spawn(async move {
            let mut stream = UnixStream::connect(&asock).await.unwrap();
            let mut hdr = [0u8; 5];
            stream.read_exact(&mut hdr).await.unwrap();
            assert_eq!(hdr[0], agent_tag::START_CAPTURE);
            let len = u32::from_le_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
            let mut cmd_buf = vec![0u8; len];
            stream.read_exact(&mut cmd_buf).await.unwrap();

            // Push one HEVC keyframe from agent -> daemon -> client
            let mut frame = Vec::new();
            frame.extend_from_slice(&1280u32.to_le_bytes());
            frame.extend_from_slice(&720u32.to_le_bytes());
            frame.push(pb::Codec::Hevc as u8);
            frame.push(frame_flags::KEYFRAME as u8);
            frame.extend_from_slice(&987654u64.to_le_bytes());
            frame.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB]);

            let mut out_hdr = [0u8; 5];
            out_hdr[0] = agent_tag::VIDEO_FRAME;
            out_hdr[1..5].copy_from_slice(&(frame.len() as u32).to_le_bytes());
            stream.write_all(&out_hdr).await.unwrap();
            stream.write_all(&frame).await.unwrap();
            tokio::time::sleep(Duration::from_millis(500)).await;
        });
        (running, agent_task)
    });

    let cfg = StartConfig {
        address: running.local_addr.to_string(),
        pairing_code: running.pairing_code.clone(),
        ..Default::default()
    };
    let session = Session::start(&client_dir, cfg).unwrap();

    let mut got_connected = false;
    for _ in 0..10 {
        if let Next::Item(ev) = session.poll_event(Duration::from_secs(2)) {
            if ev["type"] == "connected" {
                got_connected = true;
                break;
            }
        }
    }
    assert!(got_connected, "client did not pair & connect to nya-host-daemon");

    match session.next_video(Duration::from_secs(3)) {
        Next::Item(v) => {
            assert_eq!(v.header.width, 1280);
            assert_eq!(v.header.height, 720);
            assert_eq!(v.payload(), &[0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB]);
        }
        _ => panic!("client did not receive video frame relayed from HostAgent through nya-host-daemon"),
    }

    session.stop();
    let _ = rt.block_on(agent_task);
    running.stop();
    let _ = std::fs::remove_dir_all(&base);
}
