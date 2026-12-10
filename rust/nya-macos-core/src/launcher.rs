//! JSON RPC handler for `common/web/src/client` so Swift's WKWebView only
//! needs to forward `{cmd, args}` to Rust and emit state updates back.

use std::path::PathBuf;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::config::{computer_name, ClientConfig, Defaults};

pub struct AppController {
    data_dir: PathBuf,
    decode_summary: String,
    cfg: Mutex<ClientConfig>,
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
}

impl AppController {
    pub fn new(data_dir: PathBuf, decode_summary: String) -> Self {
        let cfg = ClientConfig::load(&data_dir).unwrap_or_default();
        Self {
            data_dir,
            decode_summary,
            cfg: Mutex::new(cfg),
        }
    }

    pub fn state_json(&self) -> Value {
        let cfg = self.cfg.lock().unwrap();
        self.state_from_cfg(&cfg)
    }

    fn state_from_cfg(&self, cfg: &ClientConfig) -> Value {
        let hosts: Vec<HostJs> = cfg
            .hosts
            .iter()
            .map(|h| HostJs {
                name: &h.name,
                address: &h.address,
                paired: !h.fingerprint.is_empty(),
                last_connected: h.last_connected,
                server_name: &h.server_name,
                custom_name: h.custom_name,
                settings: h.settings.as_ref(),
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
        })
    }

    pub fn call(&self, cmd: &str, args: Value) -> Result<Value, String> {
        match cmd {
            "state" => Ok(self.state_json()),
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
                    if let Some(h) = cfg.hosts.iter_mut().find(|h| h.address == addr) {
                        h.settings = Some(req.defaults);
                    } else {
                        return Err(format!("未找到设备：{addr}"));
                    }
                } else {
                    cfg.defaults = req.defaults;
                }
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "reset_host_settings" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.cfg.lock().unwrap();
                if let Some(h) = cfg.hosts.iter_mut().find(|h| h.address == addr) {
                    h.settings = None;
                }
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "add_host" | "save_host" => {
                let addr = args.get("address").and_then(Value::as_str).unwrap_or("").trim();
                let name = args.get("name").and_then(Value::as_str).map(str::trim);
                if addr.is_empty() {
                    return Err("请输入被控端地址".into());
                }
                let mut cfg = self.cfg.lock().unwrap();
                cfg.upsert_host(addr, name, None);
                if let Some(n) = name.filter(|s| !s.is_empty()) {
                    if let Some(h) = cfg.hosts.iter_mut().find(|h| h.address == addr) {
                        h.name = n.to_owned();
                        h.custom_name = true;
                    }
                }
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "rename_host" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let name = args.get("name").and_then(Value::as_str).unwrap_or("").trim();
                let mut cfg = self.cfg.lock().unwrap();
                let Some(h) = cfg.hosts.iter_mut().find(|h| h.address == addr) else {
                    return Err(format!("未找到设备：{addr}"));
                };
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
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "remove_host" | "delete_host" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.cfg.lock().unwrap();
                cfg.hosts.retain(|h| h.address != addr);
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_client_name" => {
                let name = args.get("name").and_then(Value::as_str).unwrap_or("").trim();
                let mut cfg = self.cfg.lock().unwrap();
                cfg.client_name = name.to_owned();
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_check_updates" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(true);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.check_updates = on;
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_close_to_tray" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(true);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.close_to_tray = on;
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "set_autostart" => {
                let on = args.get("on").and_then(Value::as_bool).unwrap_or(false);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.autostart = on;
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "record_connected" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let server_name = args.get("server_name").and_then(Value::as_str);
                let fp = args.get("fingerprint").and_then(Value::as_str);
                let mut cfg = self.cfg.lock().unwrap();
                cfg.upsert_host(addr, server_name, fp);
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "clear_fingerprint" => {
                let addr = args.get("address").and_then(Value::as_str).ok_or("缺少 address")?;
                let mut cfg = self.cfg.lock().unwrap();
                if let Some(h) = cfg.hosts.iter_mut().find(|h| h.address == addr) {
                    h.fingerprint.clear();
                }
                cfg.save(&self.data_dir).map_err(|e| format!("保存失败：{e:#}"))?;
                Ok(self.state_from_cfg(&cfg))
            }
            "effective_settings" => {
                let addr = args.get("address").and_then(Value::as_str).unwrap_or("");
                let cfg = self.cfg.lock().unwrap();
                let settings = cfg
                    .hosts
                    .iter()
                    .find(|h| h.address == addr)
                    .and_then(|h| h.settings.clone())
                    .unwrap_or_else(|| cfg.defaults.clone());
                let fp = cfg
                    .hosts
                    .iter()
                    .find(|h| h.address == addr)
                    .map(|h| h.fingerprint.clone())
                    .unwrap_or_default();
                Ok(json!({
                    "client_name": cfg.effective_client_name(),
                    "fingerprint": fp,
                    "settings": settings,
                }))
            }
            _ => Err(format!("未实现的命令：{cmd}")),
        }
    }
}
