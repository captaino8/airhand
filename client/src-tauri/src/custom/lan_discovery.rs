//! Zero-config LAN UDP beacon discovery + Tailscale/LAN direct `IP:Port` probe helper.
//!
//! Broadcasts only public host metadata on LAN UDP port 4435 so Airhand instances on the same
//! subnet can discover each other even without an account server, and provides validation/probing
//! for direct LAN or Tailscale `IP:Port` relay-less endpoints.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use tracing::debug;

use crate::status::StatusHub;

const BEACON_PORT: u16 = 4435;
const MULTICAST_ADDR: Ipv4Addr = Ipv4Addr::new(239, 255, 44, 33);
const PEER_TTL_SECS: u64 = 20;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LanPeer {
    pub host_key: String,
    pub name: String,
    pub os: String,
    pub platform: String,
    pub relay_server: String,
    pub control_code: String,
    pub lan_ips: Vec<String>,
    pub locked: bool,
    pub source_ip: String,
    pub last_seen: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct BeaconPacket {
    magic: String,
    host_key: String,
    name: String,
    os: String,
    platform: String,
    relay_server: String,
    control_code: String,
    lan_ips: Vec<String>,
    locked: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectTargetCheck {
    pub normalized: String,
    pub kind: String,
    pub reachable_udp: bool,
}

static PEERS: LazyLock<Mutex<HashMap<String, LanPeer>>> = LazyLock::new(Mutex::default);

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Start background LAN discovery broadcaster and listener threads.
pub fn start(hub: StatusHub) {
    let local_host_key = || -> Option<String> {
        let key = crate::config::host_security(crate::config::Realm::Relay).key?;
        let id = airhand_link::secure::Identity::from_private(key);
        Some(airhand_link::secure::hex(id.public()))
    };

    // Listener thread
    let _ = std::thread::Builder::new()
        .name("airhand-lan-listen".into())
        .spawn(move || {
            let Ok(sock) = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, BEACON_PORT))
            else {
                debug!("LAN discovery port {BEACON_PORT} already bound; listener skipped");
                return;
            };
            let _ = sock.join_multicast_v4(&MULTICAST_ADDR, &Ipv4Addr::UNSPECIFIED);
            let _ = sock.set_read_timeout(Some(Duration::from_secs(2)));
            let mut buf = [0u8; 2048];
            loop {
                match sock.recv_from(&mut buf) {
                    Ok((n, src)) => {
                        if let Ok(pkt) = serde_json::from_slice::<BeaconPacket>(&buf[..n])
                            && pkt.magic == "airhand-lan-v1"
                            && pkt.host_key.len() == 64
                        {
                            // Skip our own beacon.
                            if local_host_key().as_deref() == Some(pkt.host_key.as_str()) {
                                continue;
                            }
                            let now = now_secs();
                            let mut map = PEERS.lock().unwrap();
                            map.insert(
                                pkt.host_key.clone(),
                                LanPeer {
                                    host_key: pkt.host_key,
                                    name: pkt.name,
                                    os: pkt.os,
                                    platform: pkt.platform,
                                    relay_server: pkt.relay_server,
                                    control_code: pkt.control_code,
                                    lan_ips: pkt.lan_ips,
                                    locked: pkt.locked,
                                    source_ip: src.ip().to_string(),
                                    last_seen: now,
                                },
                            );
                        }
                    }
                    Err(_) => {
                        prune_stale();
                    }
                }
            }
        });

    // Broadcaster thread
    let _ = std::thread::Builder::new()
        .name("airhand-lan-beacon".into())
        .spawn(move || {
            let Ok(sock) = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0)) else {
                return;
            };
            let _ = sock.set_broadcast(true);
            let platform = if cfg!(target_os = "macos") {
                "mac"
            } else if cfg!(windows) {
                "windows"
            } else {
                "linux"
            };
            loop {
                std::thread::sleep(Duration::from_secs(5));
                let Some(host_key) = local_host_key() else {
                    continue;
                };
                let status = hub.borrow().host.clone();
                let Some(code) = status.code else {
                    continue;
                };
                let (name, os) = crate::sysinfo::host_identity();
                let relay_server = crate::config::watch_link().borrow().server.clone();
                let pkt = BeaconPacket {
                    magic: "airhand-lan-v1".into(),
                    host_key,
                    name,
                    os,
                    platform: platform.into(),
                    relay_server,
                    control_code: format!("{code:06}"),
                    lan_ips: super::wol::local_lan_ips(),
                    locked: super::unlock::is_screen_locked(),
                };
                if let Ok(bytes) = serde_json::to_vec(&pkt) {
                    let _ = sock.send_to(&bytes, SocketAddrV4::new(MULTICAST_ADDR, BEACON_PORT));
                    let _ =
                        sock.send_to(&bytes, SocketAddrV4::new(Ipv4Addr::BROADCAST, BEACON_PORT));
                }
            }
        });
}

fn prune_stale() {
    let now = now_secs();
    PEERS
        .lock()
        .unwrap()
        .retain(|_, p| now.saturating_sub(p.last_seen) <= PEER_TTL_SECS);
}

/// Return active LAN peers discovered within the last 20 seconds.
pub fn list_peers() -> Vec<LanPeer> {
    prune_stale();
    let mut list: Vec<LanPeer> = PEERS.lock().unwrap().values().cloned().collect();
    list.sort_by(|a, b| a.name.cmp(&b.name));
    list
}

/// Normalize and classify a direct LAN / Tailscale `IP:Port` or `host:port` target.
pub fn normalize_direct_target(raw: &str) -> Result<DirectTargetCheck, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("address is empty".into());
    }
    let normalized = if trimmed.contains(':') {
        trimmed.to_owned()
    } else {
        format!("{trimmed}:4433")
    };
    let parsed: Option<SocketAddr> = normalized.parse().ok();
    let kind = match parsed.map(|s| s.ip()) {
        Some(IpAddr::V4(v4)) => {
            let [a, b, _, _] = v4.octets();
            if a == 100 && (64..=127).contains(&b) {
                "tailscale"
            } else if super::wol::is_lan_or_tailscale(v4) {
                "lan"
            } else {
                "public"
            }
        }
        Some(IpAddr::V6(_)) => "ipv6",
        None => {
            if normalized.contains(".ts.net") {
                "tailscale"
            } else if normalized.contains(".local") {
                "mdns"
            } else {
                "host"
            }
        }
    };
    // Lightweight non-blocking UDP socket connect check verifies local routing exists.
    let reachable_udp = std::net::ToSocketAddrs::to_socket_addrs(normalized.as_str())
        .ok()
        .and_then(|mut it| it.next())
        .is_some_and(|addr| {
            let bind = if addr.is_ipv4() {
                "0.0.0.0:0"
            } else {
                "[::]:0"
            };
            UdpSocket::bind(bind)
                .and_then(|s| s.connect(addr))
                .is_ok()
        });
    Ok(DirectTargetCheck {
        normalized,
        kind: kind.into(),
        reachable_udp,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_tailscale_lan_and_mdns_targets() {
        let ts = normalize_direct_target("100.88.12.34").unwrap();
        assert_eq!(ts.normalized, "100.88.12.34:4433");
        assert_eq!(ts.kind, "tailscale");

        let lan = normalize_direct_target("192.168.1.50:4433").unwrap();
        assert_eq!(lan.kind, "lan");

        let mdns = normalize_direct_target("mac-mini.local:4433").unwrap();
        assert_eq!(mdns.kind, "mdns");

        assert!(normalize_direct_target("   ").is_err());
    }
}
