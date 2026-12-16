//! Wake-on-LAN (WoL) magic packet builder/broadcaster and local MAC / LAN IP collector.
//!
//! Used both for direct same-LAN wakeups and cross-subnet WoL relay jobs delivered by
//! `account-server` to any online sibling host under the same account.

use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};

use anyhow::{Result, bail};

/// Parse a MAC address in `AA:BB:CC:DD:EE:FF`, `AA-BB-CC-DD-EE-FF`, or `aabbccddeeff` format.
pub fn parse_mac(raw: &str) -> Result<[u8; 6]> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !matches!(c, ':' | '-' | '.' | ' '))
        .collect();
    if cleaned.len() != 12 || !cleaned.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("invalid MAC address: {raw}");
    }
    let mut out = [0u8; 6];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&cleaned[i * 2..i * 2 + 2], 16)?;
    }
    if out == [0; 6] || out == [0xFF; 6] {
        bail!("invalid broadcast/zero MAC address: {raw}");
    }
    Ok(out)
}

pub fn format_mac(mac: [u8; 6]) -> String {
    format!(
        "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]
    )
}

/// Build the standard 102-byte IEEE Wake-on-LAN magic packet: `6 x 0xFF` + `16 x MAC`.
pub fn build_magic_packet(mac: [u8; 6]) -> [u8; 102] {
    let mut pkt = [0u8; 102];
    pkt[..6].fill(0xFF);
    for i in 0..16 {
        let start = 6 + i * 6;
        pkt[start..start + 6].copy_from_slice(&mac);
    }
    pkt
}

/// Broadcast a Wake-on-LAN magic packet over UDP ports 9 and 7.
pub fn send_magic_packet(mac_str: &str, broadcast_ip: Option<&str>) -> Result<()> {
    let mac = parse_mac(mac_str)?;
    let pkt = build_magic_packet(mac);
    let sock = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0))?;
    sock.set_broadcast(true)?;

    let mut targets = Vec::new();
    if let Some(ip_str) = broadcast_ip.map(str::trim).filter(|s| !s.is_empty())
        && let Ok(ip) = ip_str.parse::<Ipv4Addr>()
    {
        targets.push(ip);
    }
    if !targets.contains(&Ipv4Addr::BROADCAST) {
        targets.push(Ipv4Addr::BROADCAST);
    }
    // Also send to subnet-directed broadcast addresses derived from local /24 interfaces.
    for local in local_lan_ips() {
        if let Ok(ip) = local.parse::<Ipv4Addr>() {
            let [a, b, c, _] = ip.octets();
            let bcast = Ipv4Addr::new(a, b, c, 255);
            if !targets.contains(&bcast) {
                targets.push(bcast);
            }
        }
    }

    let mut sent_any = false;
    for ip in targets {
        for port in [9u16, 7u16] {
            if sock.send_to(&pkt, SocketAddrV4::new(ip, port)).is_ok() {
                sent_any = true;
            }
        }
    }
    if !sent_any {
        bail!("failed to send WoL packet to any broadcast target");
    }
    Ok(())
}

/// Collect active non-loopback hardware MAC addresses for this host.
pub fn local_mac_addresses() -> Vec<String> {
    #[cfg(target_os = "macos")]
    {
        macos_macs()
    }
    #[cfg(target_os = "linux")]
    {
        linux_macs()
    }
    #[cfg(windows)]
    {
        windows_macs()
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    {
        Vec::new()
    }
}

/// Collect local RFC1918 LAN and Tailscale CGNAT (`100.64.0.0/10`) IPv4 addresses.
pub fn local_lan_ips() -> Vec<String> {
    #[cfg(unix)]
    {
        unix_ipv4s()
    }
    #[cfg(not(unix))]
    {
        Vec::new()
    }
}

pub fn is_lan_or_tailscale(ip: Ipv4Addr) -> bool {
    if ip.is_loopback() || ip.is_link_local() || ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    let [a, b, _, _] = ip.octets();
    // Private LAN (RFC1918) or Tailscale/CGNAT (100.64.0.0/10)
    a == 10
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && b == 168)
        || (a == 100 && (64..=127).contains(&b))
}

#[cfg(unix)]
fn unix_ipv4s() -> Vec<String> {
    let mut out = Vec::new();
    let mut addrs: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut addrs) } != 0 || addrs.is_null() {
        return out;
    }
    let mut cur = addrs;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        if !ifa.ifa_addr.is_null()
            && (ifa.ifa_flags as i32 & libc::IFF_UP) != 0
            && (ifa.ifa_flags as i32 & libc::IFF_LOOPBACK) == 0
            && unsafe { (*ifa.ifa_addr).sa_family as i32 } == libc::AF_INET
        {
            let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
            let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
            if is_lan_or_tailscale(ip) {
                let s = ip.to_string();
                if !out.contains(&s) {
                    out.push(s);
                }
            }
        }
        cur = ifa.ifa_next;
    }
    unsafe { libc::freeifaddrs(addrs) };
    out
}

#[cfg(target_os = "macos")]
fn macos_macs() -> Vec<String> {
    let mut out = Vec::new();
    let mut addrs: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut addrs) } != 0 || addrs.is_null() {
        return out;
    }
    let mut cur = addrs;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        if !ifa.ifa_addr.is_null()
            && !ifa.ifa_name.is_null()
            && (ifa.ifa_flags as i32 & libc::IFF_UP) != 0
            && (ifa.ifa_flags as i32 & libc::IFF_LOOPBACK) == 0
            && unsafe { (*ifa.ifa_addr).sa_family as i32 } == libc::AF_LINK
        {
            let name = unsafe { std::ffi::CStr::from_ptr(ifa.ifa_name) }
                .to_string_lossy();
            // Focus on real Ethernet / Wi-Fi interfaces (`en*`) rather than virtual tunnels.
            if name.starts_with("en") {
                let sdl = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_dl) };
                if sdl.sdl_alen == 6 {
                    let nlen = sdl.sdl_nlen as usize;
                    let base = sdl.sdl_data.as_ptr().cast::<u8>();
                    let mac = unsafe {
                        [
                            *base.add(nlen),
                            *base.add(nlen + 1),
                            *base.add(nlen + 2),
                            *base.add(nlen + 3),
                            *base.add(nlen + 4),
                            *base.add(nlen + 5),
                        ]
                    };
                    if mac != [0; 6] && mac != [0xFF; 6] {
                        let s = format_mac(mac);
                        if !out.contains(&s) {
                            out.push(s);
                        }
                    }
                }
            }
        }
        cur = ifa.ifa_next;
    }
    unsafe { libc::freeifaddrs(addrs) };
    out
}

#[cfg(target_os = "linux")]
fn linux_macs() -> Vec<String> {
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir("/sys/class/net") else {
        return out;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name == "lo" || name.starts_with("docker") || name.starts_with("veth") {
            continue;
        }
        if let Ok(raw) = std::fs::read_to_string(entry.path().join("address"))
            && let Ok(mac) = parse_mac(&raw)
        {
            let s = format_mac(mac);
            if !out.contains(&s) {
                out.push(s);
            }
        }
    }
    out
}

#[cfg(windows)]
fn windows_macs() -> Vec<String> {
    // Parse `getmac /fo csv /nh` cleanly without requiring extra Win32 IP Helper crate features.
    let mut out = Vec::new();
    let Ok(output) = std::process::Command::new("getmac")
        .args(["/fo", "csv", "/nh"])
        .output()
    else {
        return out;
    };
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        if let Some(first) = line.split(',').next() {
            let trimmed = first.trim().trim_matches('"');
            if let Ok(mac) = parse_mac(trimmed) {
                let s = format_mac(mac);
                if !out.contains(&s) {
                    out.push(s);
                }
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_mac_variants_and_builds_valid_magic_packet() {
        let a = parse_mac("aa:bb:cc:dd:ee:01").unwrap();
        let b = parse_mac("AA-BB-CC-DD-EE-01").unwrap();
        let c = parse_mac("aabbccddee01").unwrap();
        assert_eq!(a, b);
        assert_eq!(b, c);
        assert_eq!(format_mac(a), "AA:BB:CC:DD:EE:01");

        let pkt = build_magic_packet(a);
        assert_eq!(pkt.len(), 102);
        assert_eq!(&pkt[..6], &[0xFF; 6]);
        for i in 0..16 {
            assert_eq!(&pkt[6 + i * 6..6 + (i + 1) * 6], &a);
        }
        assert!(parse_mac("00:00:00:00:00:00").is_err());
        assert!(parse_mac("not-a-mac").is_err());
    }

    #[test]
    fn classifies_lan_and_tailscale_ips() {
        assert!(is_lan_or_tailscale(Ipv4Addr::new(192, 168, 1, 10)));
        assert!(is_lan_or_tailscale(Ipv4Addr::new(10, 0, 0, 5)));
        assert!(is_lan_or_tailscale(Ipv4Addr::new(100, 101, 20, 30))); // Tailscale
        assert!(!is_lan_or_tailscale(Ipv4Addr::new(127, 0, 0, 1)));
        assert!(!is_lan_or_tailscale(Ipv4Addr::new(8, 8, 8, 8)));
    }
}
