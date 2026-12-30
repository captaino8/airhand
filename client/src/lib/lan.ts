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
