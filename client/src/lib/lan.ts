import type { LanNetwork, LanSharing } from "./api";

/** 局域网直连在"服务器"里的名字（见 Rust 的 airhand_link::lan::NAMESPACE）。真的服务器地址都带端口，不会和它重名 */
export const LAN = "lan";
export const LAN_PORT = 4434;

/**
 * 用户输入的局域网地址，整理成标准写法（`192.168.1.20:4434`、`[fd00::20]:4434`），不对的返回 null。
 * 规则和 Rust 的 parse_address 一样：只接受写成数字的私网 IPv4、IPv6 ULA，不查域名；没写端口是 4434。
 * 我的设备按它区分，所以同一个地址只能有一种写法
 */
export function lanAddress(text: string): string | null {
  const s = text.normalize("NFKC").trim().toLowerCase();
  const v4 = /^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d{1,5}))?$/.exec(s);
  const v6 = v4 ? null : /^\[([\da-f:]+)\](?::(\d{1,5}))?$/.exec(s) ?? /^([\da-f:]+)$/.exec(s);
  const port = Number((v4 ?? v6)?.[2] ?? LAN_PORT);
  if (port < 1 || port > 65535) return null;
  if (v4) {
    const parts = v4[1].split(".");
    if (parts.some((p) => String(Number(p)) !== p || Number(p) > 255)) return null;
    const [a, b] = parts.map(Number);
    return a === 10 || (a === 172 && b >= 16 && b < 32) || (a === 192 && b === 168) ? `${v4[1]}:${port}` : null;
  }
  if (!v6) return null;
  try {
    const host = new URL(`http://[${v6[1]}]/`).hostname;
    return /^\[f[cd][\da-f]{2}:/.test(host) ? `${host}:${port}` : null;
  } catch {
    return null;
  }
}

const ipOf = (address: string) => address.slice(0, address.lastIndexOf(":")).replace(/^\[|\]$/g, "");

/** 这个地址所在的网络（Windows 为所有用户安装时才知道） */
export function lanNetwork(lan: LanSharing, address: string): LanNetwork | undefined {
  return lan.firewall?.networks.find((n) => n.ip === ipOf(address));
}

/** 放行了的排在最前，然后是系统认得的网络上的（WSL 之类的虚拟网卡不是），其余顺序不变 */
export function lanAddresses(lan: LanSharing): string[] {
  const rank = (a: string) => (lan.firewall?.allowed === a ? 0 : lanNetwork(lan, a) ? 1 : 2);
  return [...lan.addresses].sort((a, b) => rank(a) - rank(b));
}
