//! Client configuration persisted to `client.toml` under macOS Application Support.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SharedFolder {
    pub path: String,
    pub name: String,
    #[serde(default)]
    pub read_only: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Defaults {
    pub mode: String,
    pub fullscreen: bool,
    pub display: u32,
    pub bitrate_kbps: u32,
    pub unlimited_bitrate: bool,
    pub bitrate_policy: String,
    pub video_transport: String,
    pub max_fps: u32,
    pub encoder: String,
    pub codec: String,
    pub chroma: String,
    pub audio: bool,
    pub clipboard: bool,
    pub hw_decode: bool,
    pub vd_count: u32,
    pub physical_off: bool,
    pub block_input: bool,
    pub vd_size: String,
    pub vd_width: u32,
    pub vd_height: u32,
    pub vd_scale: bool,
    pub multi_window: bool,
    pub mic: bool,
    pub grab_keyboard: bool,
    pub shared_folders: Vec<SharedFolder>,
    pub print_mode: String,
    pub hdr: bool,
    pub transport: String,
    /// macOS-specific: swap Command and Control keys for this host.
    pub swap_cmd_ctrl: bool,
}

impl Default for Defaults {
    fn default() -> Self {
        Self {
            mode: "office".into(),
            fullscreen: false,
            display: 0,
            bitrate_kbps: 0,
            unlimited_bitrate: false,
            bitrate_policy: "auto".into(),
            video_transport: "auto".into(),
            max_fps: 0,
            encoder: "auto".into(),
            codec: "auto".into(),
            chroma: "auto".into(),
            audio: true,
            clipboard: true,
            hw_decode: true,
            vd_count: 0,
            physical_off: false,
            block_input: false,
            vd_size: "window".into(),
            vd_width: 1920,
            vd_height: 1080,
            vd_scale: true,
            multi_window: false,
            mic: false,
            grab_keyboard: true,
            shared_folders: Vec::new(),
            print_mode: "print".into(),
            hdr: true,
            transport: "auto".into(),
            swap_cmd_ctrl: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct HostEntry {
    pub name: String,
    pub address: String,
    pub fingerprint: String,
    pub last_connected: u64,
    pub server_name: String,
    pub custom_name: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settings: Option<Defaults>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ClientConfig {
    pub client_name: String,
    pub check_updates: bool,
    pub close_to_tray: bool,
    pub autostart: bool,
    pub defaults: Defaults,
    pub hosts: Vec<HostEntry>,
}

impl Default for ClientConfig {
    fn default() -> Self {
        Self {
            client_name: String::new(),
            check_updates: true,
            close_to_tray: true,
            autostart: false,
            defaults: Defaults::default(),
            hosts: Vec::new(),
        }
    }
}

impl ClientConfig {
    pub fn file_path(data_dir: &Path) -> PathBuf {
        data_dir.join("client.toml")
    }

    pub fn load(data_dir: &Path) -> Result<Self> {
        let path = Self::file_path(data_dir);
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("reading {}", path.display()))?;
        toml::from_str(&raw).with_context(|| format!("parsing {}", path.display()))
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        std::fs::create_dir_all(data_dir)?;
        let path = Self::file_path(data_dir);
        let tmp = path.with_extension("toml.tmp");
        let text = toml::to_string_pretty(self)?;
        std::fs::write(&tmp, text)?;
        std::fs::rename(&tmp, &path)?;
        Ok(())
    }

    pub fn effective_client_name(&self) -> String {
        if !self.client_name.trim().is_empty() {
            return self.client_name.trim().to_owned();
        }
        computer_name()
    }

    pub fn upsert_host(&mut self, address: &str, name: Option<&str>, fingerprint: Option<&str>) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        if let Some(h) = self.hosts.iter_mut().find(|h| h.address == address) {
            if let Some(fp) = fingerprint {
                h.fingerprint = fp.to_owned();
            }
            if let Some(n) = name {
                if !n.is_empty() {
                    h.server_name = n.to_owned();
                    if !h.custom_name {
                        h.name = n.to_owned();
                    }
                }
            }
            h.last_connected = now;
        } else {
            let display = name
                .filter(|s| !s.is_empty())
                .unwrap_or(address)
                .to_owned();
            self.hosts.push(HostEntry {
                name: display.clone(),
                address: address.to_owned(),
                fingerprint: fingerprint.unwrap_or_default().to_owned(),
                last_connected: now,
                server_name: name.unwrap_or_default().to_owned(),
                custom_name: false,
                settings: None,
            });
        }
    }
}

pub fn computer_name() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        if let Ok(s) = std::str::from_utf8(&buf[..len]) {
            let trimmed = s.trim_end_matches(".local").trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    "Mac".to_owned()
}
