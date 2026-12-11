//! Pairing links and QR SVG generation for macOS host, aligned with Windows `app/src/app/host.rs`.

use std::collections::HashSet;
use std::net::{IpAddr, SocketAddr};

use nya_transport::identity::Fingerprint;
use nya_transport::invite::Invite;
use serde_json::{json, Value};

use crate::HostConfig;

/// Maximum addresses included in a pairing QR link so the QR stays scannable.
const MAX_ADDRS: usize = 6;

/// External addresses first (`public_address`), then local IPv4 interfaces
/// (LAN & overlay VPNs like Tailscale / ZeroTier `utun*` prioritized ahead of VM bridges).
pub fn addresses(cfg: &HostConfig) -> Vec<String> {
    let mut out = Vec::new();
    for raw in cfg
        .public_address
        .split([',', '，', ';', ' '])
        .map(str::trim)
        .filter(|a| !a.is_empty())
    {
        out.push(with_port(raw, cfg.port));
    }

    let ips = match cfg.bind.parse::<IpAddr>() {
        Ok(ip) if !ip.is_unspecified() => vec![ip],
        _ => local_ips(),
    };
    out.extend(ips.into_iter().map(|ip| SocketAddr::new(ip, cfg.port).to_string()));

    let mut seen = HashSet::new();
    out.retain(|a| seen.insert(a.to_ascii_lowercase()));
    out.truncate(MAX_ADDRS);
    out
}

pub fn with_port(addr: &str, port: u16) -> String {
    if addr.parse::<SocketAddr>().is_ok() {
        return addr.to_owned();
    }
    if let Ok(ip) = addr.trim_matches(['[', ']']).parse::<IpAddr>() {
        return SocketAddr::new(ip, port).to_string();
    }
    match addr.rsplit_once(':') {
        Some((h, p)) if !h.is_empty() && p.parse::<u16>().is_ok() => addr.to_owned(),
        _ => format!("{addr}:{port}"),
    }
}

fn local_ips() -> Vec<IpAddr> {
    let Ok(ifs) = if_addrs::get_if_addrs() else {
        return Vec::new();
    };
    let mut list: Vec<(u8, IpAddr)> = ifs
        .into_iter()
        .filter_map(|iface| {
            let ip = iface.ip();
            match ip {
                IpAddr::V4(v4) if !v4.is_loopback() && !v4.is_link_local() && !v4.is_unspecified() => {
                    let name = iface.name.to_ascii_lowercase();
                    let rank = if name.starts_with("utun") || name.starts_with("zt") || name.starts_with("tun") {
                        0 // Overlay VPNs (Tailscale / ZeroTier / EasyTier)
                    } else if name.starts_with("en") {
                        1 // Wi-Fi / Ethernet
                    } else if ["bridge", "vmnet", "vmenet", "docker", "awdl", "llw"]
                        .iter()
                        .any(|k| name.contains(k))
                    {
                        3 // VM / Apple wireless direct link bridges last
                    } else {
                        2
                    };
                    Some((rank, ip))
                }
                _ => None,
            }
        })
        .collect();
    list.sort_by_key(|(rank, _)| *rank);
    list.into_iter().map(|(_, ip)| ip).collect()
}

/// Inline `<svg...>` QR code (200x200, black on white, Error Correction M).
pub fn qr_svg(link: &str) -> Option<String> {
    use qrcode::render::svg;
    let code = qrcode::QrCode::with_error_correction_level(link.as_bytes(), qrcode::EcLevel::M).ok()?;
    let rendered = code
        .render::<svg::Color>()
        .min_dimensions(200, 200)
        .dark_color(svg::Color("#000000"))
        .light_color(svg::Color("#ffffff"))
        .build();
    let idx = rendered.find("<svg")?;
    Some(rendered[idx..].to_owned())
}

/// Build the `Invite` JSON object expected by `common/web/src/host/types.ts`.
pub fn build_invite_json(cfg: &HostConfig, fp: Option<Fingerprint>, code: &str) -> Value {
    if code.is_empty() {
        return Value::Null;
    }
    let mut addrs = addresses(cfg);
    if addrs.is_empty() {
        addrs.push(format!("127.0.0.1:{}", cfg.port));
    }
    let inv = Invite {
        name: cfg.display_name(),
        addresses: addrs.clone(),
        fingerprint: fp,
        code: code.to_owned(),
    };
    let relay_servers: Vec<String> = cfg
        .relays
        .iter()
        .filter(|r| r.is_usable())
        .map(|r| r.normalized_server())
        .collect();
    let link = inv.to_link_with_relays(&relay_servers);
    let qr = qr_svg(&link);
    json!({
        "link": link,
        "qr": qr,
        "addresses": addrs,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn external_addresses_and_qr_work() {
        let cfg = HostConfig {
            port: 47100,
            public_address: "frp.example.com:7000， home.example.com".into(),
            ..Default::default()
        };
        let a = addresses(&cfg);
        assert_eq!(a[0], "frp.example.com:7000");
        assert_eq!(a[1], "home.example.com:47100");
        let svg = qr_svg("nyaremote://pair?v=1&a=127.0.0.1:47100&c=AAAA").unwrap();
        assert!(svg.starts_with("<svg"));
    }
}
