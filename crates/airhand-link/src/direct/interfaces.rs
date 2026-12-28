//! 用活动网卡补全直连候选。系统访问中转或公网时选择的出口可能全在 VPN 上。

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;

use airhand_proto::session::MAX_DIRECT_ADDRS;
use if_addrs::Interface;
use tracing::debug;

/// 系统枚举可能阻塞。枚举失败时照样发中转观察到的地址和路由选出的地址。
pub(super) async fn add(out: &mut Vec<SocketAddr>, local: SocketAddr, round: u32) {
    let interfaces = tokio::task::spawn_blocking(if_addrs::get_if_addrs)
        .await
        .map_err(std::io::Error::other)
        .and_then(|r| r);
    match interfaces {
        Ok(interfaces) => append(out, local, round, &interfaces),
        Err(e) => debug!(%e, "couldn't enumerate network interfaces for the direct path"),
    }
}

/// 公网单播 IPv6（`2000::/3`，排除 Teredo `2001::/32`、文档 `2001:db8::/32` 与 6to4 `2002::/16`）：
/// 4G/5G 蜂窝与家庭宽带大多具备公网 IPv6，可绕开运营商 IPv4 对称 CGNAT 直接打洞。
fn is_global_ipv6(ip: std::net::IpAddr) -> bool {
    let std::net::IpAddr::V6(v6) = ip else {
        return false;
    };
    let s = v6.segments();
    if (s[0] & 0xe000) != 0x2000 {
        return false;
    }
    if s[0] == 0x2001 && (s[1] == 0x0000 || s[1] == 0x0db8) {
        return false;
    }
    if s[0] == 0x2002 {
        return false;
    }
    true
}

/// APIPA (`169.254.0.0/16`) 与 Clash/Surge 等代理常用的 Fake-IP / 基准测试段 (`198.18.0.0/15`)。
pub(super) fn is_low_priority_ipv4(ip: std::net::IpAddr) -> bool {
    let std::net::IpAddr::V4(v4) = ip else {
        return false;
    };
    let o = v4.octets();
    (o[0] == 169 && o[1] == 254) || (o[0] == 198 && (o[1] == 18 || o[1] == 19))
}

fn append(out: &mut Vec<SocketAddr>, local: SocketAddr, round: u32, interfaces: &[Interface]) {
    let mut seen: BTreeSet<_> = out.iter().copied().collect();
    let mut by_interface: BTreeMap<_, BTreeSet<SocketAddr>> = BTreeMap::new();
    for iface in interfaces.iter().filter(|i| i.is_oper_up()) {
        let ip = iface.ip().to_canonical();
        if ip.is_loopback() || !super::usable_ip(ip) || (ip.is_ipv6() && local.is_ipv4()) {
            continue;
        }
        let addr = SocketAddr::new(ip, local.port());
        // 先去重再编号，避免某块双栈网卡的第 1 个公网 IPv6 已在 `out` 时把第 2 个公网 IPv6 降权到 ordinal=1。
        if seen.contains(&addr) {
            continue;
        }
        // 分层优先级：0 = 公网单播 IPv6（含蜂窝 pdp_ip0），1 = 常规 IPv4，2 = 局域/ULA IPv6，3 = Fake-IP/APIPA。
        let tier: u8 = if is_global_ipv6(ip) {
            0
        } else if is_low_priority_ipv4(ip) {
            3
        } else if ip.is_ipv4() {
            1
        } else {
            2
        };
        by_interface
            .entry((tier, iface.is_p2p(), &iface.name))
            .or_default()
            .insert(addr);
    }

    let mut pinned_v6 = Vec::new();
    let mut extra = Vec::new();
    for ((tier, point_to_point, _), addrs) in by_interface {
        for (ordinal, addr) in addrs.into_iter().enumerate() {
            if tier == 0 {
                pinned_v6.push((ordinal, point_to_point, addr));
            } else {
                extra.push((ordinal, tier, point_to_point, addr));
            }
        }
    }
    pinned_v6.sort_unstable();
    pinned_v6.retain(|(_, _, addr)| seen.insert(*addr));
    extra.sort_unstable();
    extra.retain(|(_, _, _, addr)| seen.insert(*addr));

    let room = MAX_DIRECT_ADDRS.saturating_sub(out.len());
    // 公网单播 IPv6 在所有重连轮次都置顶保留，仅对其余候选做轮转，避免第 2 轮把公网 IPv6 顶出 8 槽上限。
    let v6_take = pinned_v6.len().min(room);
    out.extend(pinned_v6.into_iter().take(v6_take).map(|(_, _, addr)| addr));

    let rem = MAX_DIRECT_ADDRS.saturating_sub(out.len());
    if rem > 0 && !extra.is_empty() {
        if extra.len() > rem {
            let skip = u64::from(round.saturating_sub(1)) * rem as u64 % extra.len() as u64;
            extra.rotate_left(skip as usize);
        }
        out.extend(extra.into_iter().take(rem).map(|(_, _, _, addr)| addr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use if_addrs::{IfAddr, IfOperStatus, Ifv4Addr, Ifv6Addr};
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

    fn iface(name: &str, ip: &str) -> Interface {
        let addr = match ip.parse().unwrap() {
            IpAddr::V4(ip) => IfAddr::V4(Ifv4Addr {
                ip,
                netmask: Ipv4Addr::UNSPECIFIED,
                prefixlen: 0,
                broadcast: None,
            }),
            IpAddr::V6(ip) => IfAddr::V6(Ifv6Addr {
                ip,
                netmask: Ipv6Addr::UNSPECIFIED,
                prefixlen: 0,
                broadcast: None,
            }),
        };
        Interface {
            name: name.to_owned(),
            addr,
            index: None,
            oper_status: IfOperStatus::Up,
            is_p2p: false,
            #[cfg(windows)]
            adapter_name: name.to_owned(),
        }
    }

    #[test]
    fn a_vpn_default_route_still_offers_the_other_lan_interfaces() {
        let observed = "203.0.113.10:43000".parse().unwrap();
        let vpn = "10.8.0.2:5000".parse().unwrap();
        let mut out = vec![observed, vpn];
        let mut tunnel = iface("vpn", "10.8.0.2");
        tunnel.is_p2p = true;
        let interfaces = [
            tunnel,
            iface("ethernet", "192.168.50.4"),
            iface("ethernet", "::ffff:192.168.50.4"),
            iface("wifi", "fd00::4"),
            iface("wan", "203.0.113.10"),
        ];
        append(&mut out, "[::]:5000".parse().unwrap(), 1, &interfaces);
        assert_eq!(out[..2], [observed, vpn]);
        assert_eq!(out.len(), 5);
        for a in ["192.168.50.4:5000", "[fd00::4]:5000", "203.0.113.10:5000"] {
            assert!(out.contains(&a.parse().unwrap()));
        }
    }

    #[test]
    fn filters_inactive_interfaces_and_unusable_addresses_for_the_socket() {
        let mut down = iface("offline", "192.168.1.4");
        down.oper_status = IfOperStatus::Down;
        let mut interfaces = vec![down];
        for ip in [
            "0.0.0.0",
            "127.0.0.1",
            "224.0.0.1",
            "255.255.255.255",
            "::",
            "::1",
            "ff02::1",
            "fe80::1",
            "169.254.1.2",
            "fd00::2",
        ] {
            interfaces.push(iface("ethernet", ip));
        }
        let mut out = Vec::new();
        append(&mut out, "0.0.0.0:5000".parse().unwrap(), 1, &interfaces);
        let v4 = "169.254.1.2:5000".parse().unwrap();
        assert_eq!(out, [v4]);
        out.clear();
        append(&mut out, "[::]:5000".parse().unwrap(), 1, &interfaces);
        assert_eq!(out, ["[fd00::2]:5000".parse().unwrap(), v4]);
    }

    #[test]
    fn retries_rotate_overflow_without_filling_the_first_offer_with_aliases() {
        let mut interfaces: Vec<_> = (1..=12)
            .map(|n| iface("virtual", &format!("10.0.0.{n}")))
            .collect();
        let lan = "192.168.1.4:5000".parse().unwrap();
        interfaces.push(iface("ethernet", "192.168.1.4"));
        let observed = "203.0.113.7:45000".parse().unwrap();
        let route = "10.8.0.1:5000".parse().unwrap();
        let mut offered = BTreeSet::new();
        for round in 1..=3 {
            let mut out = vec![observed, route];
            append(&mut out, "[::]:5000".parse().unwrap(), round, &interfaces);
            assert_eq!(out.len(), MAX_DIRECT_ADDRS);
            assert_eq!(out[..2], [observed, route]);
            if round == 1 {
                assert!(out.contains(&lan));
            }
            offered.extend(out);
            interfaces.reverse();
        }
        assert_eq!(offered.len(), interfaces.len() + 2);
    }

    #[test]
    fn global_ipv6_including_cellular_p2p_is_prioritized_in_round_one() {
        let mut interfaces: Vec<_> = (1..=10)
            .map(|n| iface(&format!("veth{n}"), &format!("172.18.0.{n}")))
            .collect();
        interfaces.push(iface("en0", "192.168.1.20"));
        interfaces.push(iface("en0", "240e:390:1234:5678::10"));
        let mut cell = iface("pdp_ip0", "2409:8900:abcd::42");
        cell.is_p2p = true;
        interfaces.push(cell);

        let observed = "203.0.113.7:45000".parse().unwrap();
        let mut out = vec![observed];
        append(&mut out, "[::]:5000".parse().unwrap(), 1, &interfaces);
        assert_eq!(out.len(), MAX_DIRECT_ADDRS);
        assert!(out.contains(&"[240e:390:1234:5678::10]:5000".parse().unwrap()));
        assert!(out.contains(&"[2409:8900:abcd::42]:5000".parse().unwrap()));
    }
}
