//! JSON RPC handler for `common/web/src/client` so Swift's WKWebView only
//! needs to forward `{cmd, args}` to Rust and emit state updates back.

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Mutex;

use nya_transport::connect::{
    format_fp_address, is_fp_address, query_relays_and_discovery, DiscoveredHost, DiscoveryReport,
};
use nya_transport::{Fingerprint, RelayNodeConfig};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::config::{computer_name, ClientConfig, Defaults};

pub struct AppController {
    data_dir: PathBuf,
    decode_summary: String,
    cfg: Mutex<ClientConfig>,
    discovery: Mutex<(bool, DiscoveryReport)>,
    rt: tokio::runtime::Runtime,
}

#[derive(Serialize)]
struct HostJs<'a> {
    name: &'a str,
    address: &'a str,
    paired: bool,
    last_connected: u64,
    server_name: &'a str,
    custom_name: bool,
    settings: Option<&'a Defaults>,
    #[serde(skip_serializing_if = "Option::is_none")]
    fingerprint_short: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    online: Option<bool>,
}

impl AppController {
    pub fn new(data_dir: PathBuf, decode_summary: String) -> Self {
        let cfg = ClientConfig::load(&data_dir).unwrap_or_default();
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("AppController tokio runtime");
        Self {
            data_dir,
            decode_summary,
            cfg: Mutex::new(cfg),
            discovery: Mutex::new((false, DiscoveryReport::default())),
            rt,
        }
    }

    pub fn state_json(&self) -> Value {
        let cfg = self.cfg.lock().unwrap();
        self.state_from_cfg(&cfg)
    }

    fn refresh_discovery_now(&self, relays: &[RelayNodeConfig], discovery_key: &str) {
        if relays.iter().all(|r| !r.is_usable()) {
            *self.discovery.lock().unwrap() = (false, DiscoveryReport::default());
            return;
        }
        let rep = self
            .rt
            .block_on(query_relays_and_discovery(relays, discovery_key));
        let has_key = !discovery_key.trim().is_empty()
            && rep.relays.iter().any(|r| r.state == "online");
        *self.discovery.lock().unwrap() = (has_key, rep);
    }

    fn local_host_fingerprint(&self) -> Option<String> {
        // 1. Query the running local `nya-host-daemon` over its Unix control socket
        //    (works even when `/Library/Application Support/NyaRemoteControl` is 0700 root).
        for sock_path in ["/var/run/nyaremote-control.sock", "/tmp/nyaremote-control.sock"] {
            for cmd in ["status_public", "status"] {
                if let Some(fp) = query_daemon_fingerprint(sock_path, cmd) {
                    return Some(fp);
                }
            }
        }
        // 2. Fallback: direct file read (standalone / readable data dir).
        let candidates = [
            PathBuf::from("/Library/Application Support/NyaRemoteControl/identity.cert.der"),
            self.data_dir.join("host/identity.cert.der"),
        ];
        for p in candidates {
            if let Ok(der) = std::fs::read(&p) {
                if !der.is_empty() {
                    return Some(Fingerprint::of_der(&der).to_hex());
                }
            }
        }
        None
    }

    fn state_from_cfg(&self, cfg: &ClientConfig) -> Value {
        let (has_presence, rep) = self.discovery.lock().unwrap().clone();
        let online_set: HashSet<String> = rep
            .online_fingerprints
            .iter()
            .map(|f| f.to_ascii_lowercase())
            .collect();
        let saved_fps: HashSet<String> = cfg
            .hosts
            .iter()
            .filter(|h| !h.fingerprint.is_empty())
            .map(|h| h.fingerprint.to_ascii_lowercase())
            .collect();

        let hosts: Vec<HostJs> = cfg
            .hosts
            .iter()
            .map(|h| {
                let fp_parsed = Fingerprint::from_hex(&h.fingerprint);
                let online = if has_presence && !h.fingerprint.is_empty() {
                    Some(online_set.contains(&h.fingerprint.to_ascii_lowercase()))
                } else {
                    None
                };
                HostJs {
                    name: &h.name,
                    address: &h.address,
                    paired: !h.fingerprint.is_empty(),
                    last_connected: h.last_connected,
                    server_name: &h.server_name,
                    custom_name: h.custom_name,
                    settings: h.settings.as_ref(),
                    fingerprint_short: fp_parsed.map(|f| f.short()),
                    online,
                }
            })
            .collect();

        let self_fp = self.local_host_fingerprint();
        let unpaired_discovered: Vec<DiscoveredHost> = rep
            .discovered
            .into_iter()
            .filter(|d| {
                let fp = d.fingerprint.to_ascii_lowercase();
                !saved_fps.contains(&fp) && self_fp.as_deref() != Some(fp.as_str())
            })
            .collect();

        json!({
            "version": env!("CARGO_PKG_VERSION"),
            "computer": cfg.effective_client_name(),
            "client_name": cfg.client_name,
            "computer_name": computer_name(),
            "check_updates": cfg.check_updates,
            "close_to_tray": cfg.close_to_tray,
            "autostart": cfg.autostart,
            "update": { "state": "idle" },
            "decode": self.decode_summary,
            "hosts": hosts,
            "defaults": cfg.defaults,
            "platform": "macos",
            "relays": cfg.relays,
            "discovery_key": cfg.discovery_key,
            "relay_status": rep.relays,
            "discovered": unpaired_discovered,
        })
    }

    pub fn call(&self, cmd: &str, args: Value) -> Result<Value, String> {
        match cmd {
            "state" => {
                let (relays, dkey, should_probe) = {
                    let cfg = self.cfg.lock().unwrap();
                    let probed = self.discovery.lock().unwrap().1.relays.is_empty();
                    (
                        cfg.relays.clone(),
                        cfg.discovery_key.clone(),
                        probed && cfg.relays.iter().any(|r| r.is_usable()),
                    )
                };
                if should_probe {
                    self.refresh_discovery_now(&relays, &dkey);
                }
                Ok(self.state_json())
            }
            "refresh_discovery" => {
                let (relays, dkey) = {
                    let cfg = self.cfg.lock().unwrap();
                    (cfg.relays.clone(), cfg.discovery_key.clone())
                };
                self.refresh_discovery_now(&relays, &dkey);
                Ok(self.state_json())
            }
            "set_relays" => {
                #[derive(Deserialize)]
                struct Req {
                    #[serde(default)]
                    relays: Vec<RelayNodeConfig>,
                    #[serde(default)]
                    discovery_key: String,
                }
                let req: Req = serde_json::from_value(args).map_err(|e| e.to_string())?;
                {
                    let mut cfg = self.cfg.lock().unwrap();
                    cfg.relays = req.relays.clone();
                    cfg.discovery_key = req.discovery_key.trim().to_owned();
                    cfg.save(&self.data_dir)
                        .map_err(|e| format!("保存失败：{e:#}"))?;
                }
                self.refresh_discovery_now(&req.relays, req.discovery_key.trim());
                Ok(self.state_json())
            }
            "set_host_address" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let new_addr = args
                    .get("new_address")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let mut cfg = self.cfg.lock().unwrap();
                let Some(idx) = cfg.find_host_index(addr) else {
                    return Err(format!("未找到设备：{addr}"));
                };
                let target_addr = if new_addr.is_empty() {
                    let Some(fp) = Fingerprint::from_hex(&cfg.hosts[idx].fingerprint) else {
                        return Err("该设备尚未配对，不能清空直连地址".into());
                    };
                    format_fp_address(&fp)
                } else {
                    new_addr.to_owned()
                };
                if cfg
                    .hosts
                    .iter()
                    .enumerate()
                    .any(|(i, h)| i != idx && h.address == target_addr)
                {
                    return Err("该地址已存在于另一台设备中".into());
                }
                let old_was_addr_name =
                    !cfg.hosts[idx].custom_name && cfg.hosts[idx].name == cfg.hosts[idx].address;
                cfg.hosts[idx].address = target_addr.clone();
                if old_was_addr_name && !is_fp_address(&target_addr) {
                    cfg.hosts[idx].name = target_addr;
                }
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "start_page" => Ok(Value::Null),
            "save_defaults" => {
                #[derive(Deserialize)]
                struct Req {
                    defaults: Defaults,
                    #[serde(default)]
                    address: Option<String>,
                }
                let req: Req = serde_json::from_value(args).map_err(|e| e.to_string())?;
                let mut cfg = self.cfg.lock().unwrap();
                if let Some(addr) = req.address {
                    if let Some(idx) = cfg.find_host_index(&addr) {
                        cfg.hosts[idx].settings = Some(req.defaults);
                    } else {
                        return Err(format!("未找到设备：{addr}"));
                    }
                } else {
                    cfg.defaults = req.defaults;
                }
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "reset_host_settings" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.cfg.lock().unwrap();
                if let Some(idx) = cfg.find_host_index(addr) {
                    cfg.hosts[idx].settings = None;
                }
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "add_host" | "save_host" => {
                let addr = args
                    .get("address")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let name = args.get("name").and_then(Value::as_str).map(str::trim);
                if addr.is_empty() {
                    return Err("请输入被控端地址".into());
                }
                let mut cfg = self.cfg.lock().unwrap();
                cfg.upsert_host(addr, name, None);
                if let Some(n) = name.filter(|s| !s.is_empty()) {
                    if let Some(idx) = cfg.find_host_index(addr) {
                        cfg.hosts[idx].name = n.to_owned();
                        cfg.hosts[idx].custom_name = true;
                    }
                }
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "rename_host" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let name = args
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let mut cfg = self.cfg.lock().unwrap();
                let Some(idx) = cfg.find_host_index(addr) else {
                    return Err(format!("未找到设备：{addr}"));
                };
                let h = &mut cfg.hosts[idx];
                if name.is_empty() {
                    h.custom_name = false;
                    h.name = if h.server_name.is_empty() {
                        h.address.clone()
                    } else {
                        h.server_name.clone()
                    };
                } else {
                    h.custom_name = true;
                    h.name = name.to_owned();
                }
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "remove_host" | "delete_host" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.cfg.lock().unwrap();
                cfg.hosts.retain(|h| h.address != addr);
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_client_name" => {
                let name = args
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                let mut cfg = self.cfg.lock().unwrap();
                cfg.client_name = name.to_owned();
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_check_updates" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(true);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.check_updates = on;
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_close_to_tray" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(true);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.close_to_tray = on;
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_autostart" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(false);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.autostart = on;
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "record_connected" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let server_name = args.get("server_name").and_then(Value::as_str);
                let fp = args.get("fingerprint").and_then(Value::as_str);
                let direct_addr = args.get("direct_addr").and_then(Value::as_str);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.upsert_host_with_direct(addr, server_name, fp, direct_addr);
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "clear_fingerprint" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.cfg.lock().unwrap();
                if let Some(idx) = cfg.find_host_index(addr) {
                    cfg.hosts[idx].fingerprint.clear();
                }
                cfg.save(&self.data_dir)
                    .map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "effective_settings" => {
                let addr = args.get("address").and_then(Value::as_str).unwrap_or("");
                let cfg = self.cfg.lock().unwrap();
                let idx = cfg.find_host_index(addr);
                let settings = idx
                    .and_then(|i| cfg.hosts[i].settings.clone())
                    .unwrap_or_else(|| cfg.defaults.clone());
                let fp = idx
                    .map(|i| cfg.hosts[i].fingerprint.clone())
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        addr.trim()
                            .strip_prefix("fp:")
                            .and_then(Fingerprint::from_hex)
                            .map(|f| f.to_hex())
                    })
                    .unwrap_or_default();
                let last_direct_addr = idx
                    .map(|i| cfg.hosts[i].last_direct_addr.clone())
                    .unwrap_or_default();
                Ok(json!({
                    "client_name": cfg.effective_client_name(),
                    "fingerprint": fp,
                    "last_direct_addr": last_direct_addr,
                    "relays": cfg.relays,
                    "settings": settings,
                }))
            }
            _ => Err(format!("未实现的命令：{cmd}")),
        }
    }
}

fn query_daemon_fingerprint(sock_path: &str, cmd: &str) -> Option<String> {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    use std::time::Duration;

    let mut stream = UnixStream::connect(sock_path).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(300)));
    let req = format!("{{\"cmd\":\"{cmd}\"}}\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut line = String::new();
    let mut reader = BufReader::new(stream);
    reader.read_line(&mut line).ok()?;
    let v: Value = serde_json::from_str(&line).ok()?;
    if !v.get("ok").and_then(Value::as_bool).unwrap_or(false) {
        return None;
    }
    let fp = v
        .get("data")
        .and_then(|d| d.get("fingerprint"))
        .and_then(Value::as_str)?
        .trim();
    if fp.len() == 64 {
        Some(fp.to_ascii_lowercase())
    } else {
        None
    }
}
