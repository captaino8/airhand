// 局域网直连的地址：和 Rust 的 airhand_link::lan::parse_address 接受同样的地址、整理成同样的写法
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import type { LanSharing } from "../src/lib/api.ts";
import { lanAddress, lanAddresses, lanNetwork } from "../src/lib/lan.ts";

test("只接受写成数字的私网地址，整理成一种写法", () => {
  for (const [text, want] of [
    ["192.168.1.20:4434", "192.168.1.20:4434"],
    [" 192.168.1.20 ", "192.168.1.20:4434"],
    ["１９２.168.1.20：5000", "192.168.1.20:5000"],
    ["10.0.0.1:1", "10.0.0.1:1"],
    ["172.16.0.1:65535", "172.16.0.1:65535"],
    ["172.31.255.1", "172.31.255.1:4434"],
    ["[fd00::20]:4434", "[fd00::20]:4434"],
    ["[FD00:0:0:0:0:0:0:20]:4434", "[fd00::20]:4434"],
    ["fd00::20", "[fd00::20]:4434"],
    ["[fc12:0:1::2]", "[fc12:0:1::2]:4434"],
  ]) assert.equal(lanAddress(text), want, text);
  for (const text of [
    "", "482913", "192.168.1", "192.168.1.256", "192.168.01.2", "192.168.1.20:0", "192.168.1.20:65536", "192.168.1.20:",
    "8.8.8.8:4434", "172.32.0.1", "100.64.0.1", "169.254.1.1", "127.0.0.1:4434", "0.0.0.0",
    "[2001:db8::1]:4434", "[fe80::1]:4434", "[::1]:4434", "[::ffff:10.0.0.1]:4434", "[fd00::1%en0]:4434", "fd00::1::2", "fd",
    "pc.local:4434", "http://192.168.1.20", "192.168.1.20:4434/x", "192.168.1.20 4434",
  ]) assert.equal(lanAddress(text), null, text);
});

test("放行了的地址排最前，虚拟网卡的排最后", () => {
  const wsl = "172.20.16.1:4434", wifi = "192.168.1.20:4434", v6 = "[fd00::1]:4434";
  const network = {
    identity: "a/n/c", name: "Home", interface: "WLAN", ip: "192.168.1.20", subnet: "192.168.1.0/24",
    profile: "Public", policy: "Enabled",
  } as const;
  const lan: LanSharing = {
    enabled: true, port: 4434, state: null, addresses: [wsl, wifi, v6], pairing: null, pairingLocked: false, paired: 0,
    firewall: { networks: [network, { ...network, ip: "fd00::1", subnet: "fd00::/64" }], allowed: v6, failed: false },
  };
  assert.deepEqual(lanAddresses(lan), [v6, wifi, wsl]);
  assert.equal(lanNetwork(lan, wifi), network);
  assert.equal(lanNetwork(lan, v6)?.subnet, "fd00::/64");
  assert.equal(lanNetwork(lan, wsl), undefined);
  assert.deepEqual(lanAddresses({ ...lan, firewall: null }), lan.addresses);
});

test("卸载时不按程序删除防火墙规则，用户自己建的要留着", () => {
  const hooks = readFileSync(new URL("../src-tauri/windows/hooks.nsh", import.meta.url), "utf8");
  assert.doesNotMatch(hooks, /firewall\s+delete\s+rule/i);
});
