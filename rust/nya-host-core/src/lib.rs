//! Phase 2 macOS host shared configuration, pairing store, and control socket path.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

pub const CONTROL_SOCKET_PATH: &str = "/var/run/nyaremote-control.sock";
pub const AGENT_SOCKET_PATH: &str = "/var/run/nyaremote-agent.sock";
pub const SYSTEM_DATA_DIR: &str = "/Library/Application Support/NyaRemoteControl";

/// Binary packet tags on `AGENT_SOCKET_PATH`: `[u8 tag][u32 LE len][payload]`.
pub mod agent_tag {
    pub const VIDEO_FRAME: u8 = 1;
    pub const AUDIO_OPUS: u8 = 2;
    pub const DISPLAY_INFO_JSON: u8 = 3;
    pub const START_CAPTURE: u8 = 10;
    pub const STOP_CAPTURE: u8 = 11;
    pub const FORCE_KEYFRAME: u8 = 12;
    pub const INPUT_JSON: u8 = 13;
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct HostConfig {
    pub port: u16,
    pub bind: String,
    pub name: String,
    pub encoder: String,
    pub office_bitrate_kbps: u32,
    pub game_bitrate_kbps: u32,
    pub max_fps: u32,
    pub audio: bool,
    pub log_level: String,
    pub check_updates: bool,
    pub public_address: String,
}

impl Default for HostConfig {
    fn default() -> Self {
        Self {
            port: nya_proto::DEFAULT_PORT,
            bind: "::".into(),
            name: String::new(),
            encoder: "videotoolbox".into(),
            office_bitrate_kbps: 0,
            game_bitrate_kbps: 0,
            max_fps: 120,
            audio: true,
            log_level: "info".into(),
            check_updates: true,
            public_address: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairedClient {
    pub fingerprint: String,
    pub name: String,
    pub paired_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PairedStore {
    pub pairing_code: String,
    pub clients: Vec<PairedClient>,
}

impl HostConfig {
    pub fn load(data_dir: &Path) -> Result<Self> {
        let path = data_dir.join("server.toml");
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("reading {}", path.display()))?;
        toml::from_str(&raw).with_context(|| format!("parsing {}", path.display()))
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        std::fs::create_dir_all(data_dir)?;
        let path = data_dir.join("server.toml");
        std::fs::write(path, toml::to_string_pretty(self)?)?;
        Ok(())
    }
}

impl PairedStore {
    pub fn load_or_init(data_dir: &Path) -> Result<Self> {
        let path = data_dir.join("paired.json");
        if path.exists() {
            let raw = std::fs::read_to_string(&path)?;
            let mut s: Self = serde_json::from_str(&raw)?;
            if s.pairing_code.is_empty() {
                s.pairing_code = nya_transport::pairing::PairingKey::generate().to_code();
                s.save(data_dir)?;
            }
            return Ok(s);
        }
        let s = Self {
            pairing_code: nya_transport::pairing::PairingKey::generate().to_code(),
            clients: Vec::new(),
        };
        s.save(data_dir)?;
        Ok(s)
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        std::fs::create_dir_all(data_dir)?;
        let path = data_dir.join("paired.json");
        std::fs::write(path, serde_json::to_string_pretty(self)?)?;
        Ok(())
    }
}

pub fn default_data_dir() -> PathBuf {
    PathBuf::from(SYSTEM_DATA_DIR)
}
