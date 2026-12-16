// Isolated Phase 2 Home panel: Account & Cloud Device Directory, Cross-Subnet WoL,
// Zero-Knowledge Unlock Password Vault, LAN Discovery, Tailscale/LAN IP:Port check, & Guest Codes.
import { useCallback, useEffect, useMemo, useState } from "react";
import { fmtCode, openSession } from "../lib/actions";
import { bestCodec } from "../lib/codec";
import { presetSettings } from "../lib/presets";
import { store, useStore } from "../lib/store";
import {
  isDesktopCustomAvailable,
  phase2Api,
  type AccountStatus,
  type CloudDevice,
  type DirectTargetCheck,
  type GuestCodeInfo,
  type LanPeer,
  type VaultEntryMeta,
} from "./phase2-api";

type Tab = "account" | "lan" | "guest";

export function AccountDevicesPanel() {
  if (!isDesktopCustomAvailable()) return null;
  return <AccountDevicesPanelInner />;
}

function AccountDevicesPanelInner() {
  const [tab, setTab] = useState<Tab>("account");
  const [status, setStatus] = useState<AccountStatus | null>(null);
  const [devices, setDevices] = useState<CloudDevice[]>([]);
  const [vaultMap, setVaultMap] = useState<Map<string, VaultEntryMeta>>(new Map());
  const [lanPeers, setLanPeers] = useState<LanPeer[]>([]);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ tone: "good" | "bad" | "muted"; text: string } | null>(null);

  // Auth form state
  const [registerMode, setRegisterMode] = useState(false);
  const [serverUrl, setServerUrl] = useState("");
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [inviteCode, setInviteCode] = useState("");

  // Vault modal state
  const [vaultTarget, setVaultTarget] = useState<CloudDevice | null>(null);
  const [vaultPass, setVaultPass] = useState("");
  const [vaultAuto, setVaultAuto] = useState(true);
  const [vaultBio, setVaultBio] = useState(true);

  // Direct LAN/Tailscale check state
  const [directInput, setDirectInput] = useState("");
  const [directCheck, setDirectCheck] = useState<DirectTargetCheck | null>(null);

  // Guest code state
  const [guestCreated, setGuestCreated] = useState<GuestCodeInfo | null>(null);
  const [guestRedeemCode, setGuestRedeemCode] = useState("");
  const [guestRedeemServer, setGuestRedeemServer] = useState("");

  const preset = useStore((s) => s.draft.preset);
  const codec = bestCodec(useStore((s) => s.decoders));

  const refreshAll = useCallback(async () => {
    try {
      const [st, vm, peers] = await Promise.all([
        phase2Api.accountStatus(),
        phase2Api.vaultList(),
        phase2Api.lanPeers(),
      ]);
      setStatus(st);
      setServerUrl((prev) => prev || st.serverUrl);
      setGuestRedeemServer((prev) => prev || st.serverUrl);
      setVaultMap(new Map(vm.map((e) => [e.hostKey, e])));
      setLanPeers(peers);
      if (st.signedIn) {
        const list = await phase2Api.accountDevices();
        setDevices(list);
      } else {
        setDevices([]);
      }
    } catch (e) {
      setMsg({ tone: "bad", text: String(e) });
    }
  }, []);

  useEffect(() => {
    void refreshAll();
    const timer = window.setInterval(() => void refreshAll(), 15_000);
    return () => window.clearInterval(timer);
  }, [refreshAll]);

  const grouped = useMemo(() => {
    const groups = new Map<string, CloudDevice[]>();
    for (const d of devices) {
      const key = d.groupName?.trim() || "默认分组";
      const arr = groups.get(key) ?? [];
      arr.push(d);
      groups.set(key, arr);
    }
    return [...groups.entries()];
  }, [devices]);

  const connectDevice = (code: string, hostKey?: string) => {
    if (!code || code.length !== 6) {
      setMsg({ tone: "bad", text: "该设备暂无有效 6 位控制码（可能离线）" });
      return;
    }
    // Seed known hostKey in local store if missing so Noise IK verifies the exact host.
    if (hostKey && hostKey.length === 64) {
      const relay = store.get().selectedServer || store.get().servers[0]?.server || "";
      const existing = store.get().devices.find((d) => d.code === code && d.server === relay);
      if (existing && !existing.hostKey) {
        existing.hostKey = hostKey;
      }
    }
    void openSession(code, presetSettings(preset, codec), { mode: "desktop" });
  };

  const handleAuth = async (e: React.FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setMsg(null);
    try {
      const next = registerMode
        ? await phase2Api.accountRegister(serverUrl, username, password, inviteCode)
        : await phase2Api.accountLogin(serverUrl, username, password);
      setStatus(next);
      setPassword("");
      setMsg({ tone: "good", text: `已登录账号 ${next.username}` });
      await refreshAll();
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    } finally {
      setBusy(false);
    }
  };

  const handleLogout = async () => {
    setBusy(true);
    try {
      const next = await phase2Api.accountLogout();
      setStatus(next);
      setDevices([]);
      setMsg({ tone: "muted", text: "已退出账号登录" });
    } finally {
      setBusy(false);
    }
  };

  const handleWake = async (d: CloudDevice) => {
    setBusy(true);
    setMsg(null);
    try {
      const res = await phase2Api.accountWakeDevice(d.id, d.macAddrs[0] ?? null);
      setMsg({
        tone: "good",
        text: `已发送 WoL 唤醒指令（同账号在线代发节点：${res.onlineHelpers ?? 0} 台）`,
      });
    } catch (err) {
      setMsg({ tone: "bad", text: `唤醒失败：${String(err)}` });
    } finally {
      setBusy(false);
    }
  };

  const handleKick = async (d: CloudDevice) => {
    try {
      await phase2Api.accountKickDevice(d.id);
      setMsg({ tone: "good", text: `已向 ${d.alias || d.name} 下发踢下线指令` });
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    }
  };

  const openVaultModal = (d: CloudDevice) => {
    const existing = vaultMap.get(d.hostKey);
    setVaultTarget(d);
    setVaultPass("");
    setVaultAuto(existing?.autoUnlock ?? true);
    setVaultBio(existing?.requireBiometric ?? true);
  };

  const handleVaultSave = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!vaultTarget) return;
    setBusy(true);
    try {
      if (vaultPass.trim()) {
        await phase2Api.vaultSave(vaultTarget.hostKey, vaultPass, vaultAuto, vaultBio);
      } else if (vaultMap.has(vaultTarget.hostKey)) {
        await phase2Api.vaultUpdateFlags(vaultTarget.hostKey, vaultAuto, vaultBio);
      } else {
        setMsg({ tone: "bad", text: "请输入被控端系统解锁密码" });
        setBusy(false);
        return;
      }
      setVaultPass("");
      setVaultTarget(null);
      setMsg({ tone: "good", text: "已加密保存到本机安全库（绝不上传服务器）" });
      await refreshAll();
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    } finally {
      setBusy(false);
    }
  };

  const handleVaultDelete = async () => {
    if (!vaultTarget) return;
    await phase2Api.vaultDelete(vaultTarget.hostKey);
    setVaultTarget(null);
    setMsg({ tone: "muted", text: "已从本机钥匙串移除解锁密码" });
    await refreshAll();
  };

  const handleDirectProbe = async (e: React.FormEvent) => {
    e.preventDefault();
    setMsg(null);
    try {
      const res = await phase2Api.checkDirectTarget(directInput);
      setDirectCheck(res);
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    }
  };

  const handleCreateGuest = async () => {
    setBusy(true);
    setMsg(null);
    try {
      const info = await phase2Api.guestCodeCreate("临时协助", 900);
      setGuestCreated(info);
      try {
        await navigator.clipboard.writeText(info.code);
        setMsg({ tone: "good", text: `一次性协助码 ${info.code} 已复制（15 分钟有效，用完即焚）` });
      } catch {
        setMsg({ tone: "good", text: `一次性协助码：${info.code}` });
      }
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    } finally {
      setBusy(false);
    }
  };

  const handleRedeemGuest = async (e: React.FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setMsg(null);
    try {
      const info = await phase2Api.guestCodeRedeem(guestRedeemServer, guestRedeemCode);
      store.patchDraft({
        code: info.controlCode,
        pairing: info.pairingCode ?? "",
        error: null,
      });
      setGuestRedeemCode("");
      setMsg({ tone: "good", text: `已核销访客码，正在连接 ${fmtCode(info.controlCode)}` });
      void openSession(info.controlCode, presetSettings(preset, codec), {
        mode: "desktop",
        pairing: info.pairingCode ?? undefined,
      });
    } catch (err) {
      setMsg({ tone: "bad", text: `协助码无效或已使用：${String(err)}` });
    } finally {
      setBusy(false);
    }
  };

  return (
    <section className="card devices" style={{ gridColumn: "1 / -1" }} aria-label="云账号与局域网设备">
      <header className="card-head" style={{ flexWrap: "wrap", gap: 8 }}>
        <h2 className="card-title">
          云设备与免密解锁
          {status?.signedIn && <span className="badge">@{status.username}</span>}
        </h2>
        <div style={{ display: "flex", gap: 6, flexWrap: "wrap", alignItems: "center" }}>
          <button
            className={tab === "account" ? "primary-btn small" : "ghost-btn small"}
            onClick={() => setTab("account")}
          >
            账号设备 ({devices.length})
          </button>
          <button
            className={tab === "lan" ? "primary-btn small" : "ghost-btn small"}
            onClick={() => setTab("lan")}
          >
            局域网 / Tailscale ({lanPeers.length})
          </button>
          <button
            className={tab === "guest" ? "primary-btn small" : "ghost-btn small"}
            onClick={() => setTab("guest")}
          >
            一次性访客码
          </button>
          <button className="ghost-btn small" onClick={() => void refreshAll()}>
            刷新
          </button>
          {status?.signedIn && (
            <button
              className="ghost-btn small"
              disabled={busy}
              onClick={async () => {
                setBusy(true);
                try {
                  const relays = await phase2Api.accountSyncRelays();
                  setMsg({
                    tone: "good",
                    text: relays.length
                      ? `已从后台同步 ${relays.length} 个中继配置（主中继：${relays[0].server}）`
                      : "后台尚未配置自定义中继，继续使用默认中继",
                  });
                } catch (e) {
                  setMsg({ tone: "bad", text: `同步中继失败：${String(e)}` });
                } finally {
                  setBusy(false);
                }
              }}
            >
              同步中继
            </button>
          )}
          {status?.signedIn && (
            <button className="danger-ghost small" disabled={busy} onClick={() => void handleLogout()}>
              退出账号
            </button>
          )}
        </div>
      </header>

      {msg && (
        <div className={`alert ${msg.tone === "bad" ? "bad" : msg.tone === "good" ? "" : ""}`} role="status">
          <span className="alert-text">{msg.text}</span>
        </div>
      )}

      {tab === "account" && !status?.signedIn && (
        <form onSubmit={(e) => void handleAuth(e)} style={{ display: "grid", gap: 10, maxWidth: 480 }}>
          <div className="field">
            <label className="field-label">账号 Sidecar 地址（默认 `liutian` 4434 端口）</label>
            <input
              type="text"
              required
              value={serverUrl}
              onChange={(e) => setServerUrl(e.currentTarget.value)}
              placeholder="http://relay.example.com:4434"
            />
          </div>
          <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8 }}>
            <input
              type="text"
              required
              value={username}
              onChange={(e) => setUsername(e.currentTarget.value)}
              placeholder="用户名"
              autoComplete="username"
            />
            <input
              type="password"
              required
              value={password}
              onChange={(e) => setPassword(e.currentTarget.value)}
              placeholder="密码（至少 8 位）"
              autoComplete={registerMode ? "new-password" : "current-password"}
            />
          </div>
          {registerMode && (
            <input
              type="text"
              value={inviteCode}
              onChange={(e) => setInviteCode(e.currentTarget.value)}
              placeholder="邀请码（若服务端配置了 ACCOUNT_INVITE_CODE）"
            />
          )}
          <div style={{ display: "flex", gap: 8, alignItems: "center" }}>
            <button type="submit" className="primary-btn small" disabled={busy}>
              {registerMode ? "注册并登录" : "登录账号"}
            </button>
            <button
              type="button"
              className="text-btn"
              onClick={() => setRegisterMode((v) => !v)}
            >
              {registerMode ? "已有账号？去登录" : "首次使用？注册账号"}
            </button>
          </div>
        </form>
      )}

      {tab === "account" && status?.signedIn && (
        <div style={{ display: "grid", gap: 12 }}>
          {grouped.length === 0 ? (
            <p className="field-hint">
              当前账号暂无已上报设备。本机每 15 秒自动上报一次在线状态与 WoL MAC 地址。
            </p>
          ) : (
            grouped.map(([group, list]) => (
              <div key={group} style={{ display: "grid", gap: 8 }}>
                <div className="field-hint" style={{ fontWeight: 600 }}>{group}</div>
                <ul className="device-grid" role="list">
                  {list.map((d) => {
                    const savedVault = vaultMap.get(d.hostKey);
                    return (
                      <li key={d.id} className="device-item">
                        <button
                          className="device-open"
                          disabled={!d.online || !d.controlCode}
                          onClick={() => connectDevice(d.controlCode, d.hostKey)}
                          title={`${d.os} · ${d.lanAddrs.join(", ")}`}
                        >
                          <span className="device-meta">
                            <span className="device-name ellipsis">
                              <span
                                className={`dot ${d.online ? "live" : ""}`}
                                style={{
                                  display: "inline-block",
                                  marginRight: 6,
                                  background: d.online ? "#22c55e" : "#94a3b8",
                                }}
                              />
                              {d.alias || d.name}
                              {d.locked && <span className="badge" style={{ marginLeft: 6 }}>已锁屏</span>}
                              {savedVault && (
                                <span className="badge" style={{ marginLeft: 6 }}>
                                  {savedVault.autoUnlock ? "自动解锁" : "已存密码"}
                                </span>
                              )}
                            </span>
                            <span className="device-sub">
                              <span>{d.controlCode ? fmtCode(d.controlCode) : "离线"}</span>
                              <span>· {d.os || d.platform}</span>
                              {d.macAddrs[0] && <span>· WoL {d.macAddrs[0]}</span>}
                            </span>
                          </span>
                        </button>
                        <div className="device-actions">
                          {!d.online && d.macAddrs.length > 0 && (
                            <button
                              className="ghost-btn small"
                              disabled={busy}
                              onClick={() => void handleWake(d)}
                              title="通过同账号在线设备代发 WoL 魔术包"
                            >
                              唤醒
                            </button>
                          )}
                          <button
                            className="ghost-btn small"
                            onClick={() => openVaultModal(d)}
                            title="在本机钥匙串/DPAPI 管理解锁密码"
                          >
                            解锁密码
                          </button>
                          {d.online && (
                            <button
                              className="ghost-btn small"
                              onClick={() => void handleKick(d)}
                              title="断开该设备当前所有远程连接"
                            >
                              踢下线
                            </button>
                          )}
                        </div>
                      </li>
                    );
                  })}
                </ul>
              </div>
            ))
          )}
        </div>
      )}

      {tab === "lan" && (
        <div style={{ display: "grid", gap: 12 }}>
          <form onSubmit={(e) => void handleDirectProbe(e)} style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
            <input
              type="text"
              value={directInput}
              onChange={(e) => setDirectInput(e.currentTarget.value)}
              placeholder="局域网 / Tailscale 地址，例如 100.x.x.x:4433 或 192.168.1.50:4433"
              style={{ flex: "1 1 280px" }}
            />
            <button type="submit" className="primary-btn small">探测直连可达性</button>
          </form>
          {directCheck && (
            <div className="alert">
              <span className="alert-text">
                目标 <strong>{directCheck.normalized}</strong>（类型：{directCheck.kind}）—
                {directCheck.reachableUdp ? " 路由可达（可在设置→服务器添加为直连中继或优先直连）" : " 本地路由不可达"}
              </span>
            </div>
          )}
          {lanPeers.length === 0 ? (
            <p className="field-hint">
              正在监听局域网 UDP 4435 广播，同一网段在线的 Airhand 设备会自动出现在这里。
            </p>
          ) : (
            <ul className="device-grid" role="list">
              {lanPeers.map((p) => (
                <li key={p.hostKey} className="device-item">
                  <button
                    className="device-open"
                    onClick={() => connectDevice(p.controlCode, p.hostKey)}
                  >
                    <span className="device-meta">
                      <span className="device-name ellipsis">
                        {p.name}
                        {p.locked && <span className="badge" style={{ marginLeft: 6 }}>已锁屏</span>}
                      </span>
                      <span className="device-sub">
                        <span>{fmtCode(p.controlCode)}</span>
                        <span>· LAN {p.sourceIp}</span>
                        <span>· {p.os}</span>
                      </span>
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}

      {tab === "guest" && (
        <div style={{ display: "grid", gap: 12, maxWidth: 520 }}>
          {status?.signedIn && (
            <div style={{ display: "flex", gap: 8, alignItems: "center", flexWrap: "wrap" }}>
              <button className="primary-btn small" disabled={busy} onClick={() => void handleCreateGuest()}>
                为本机生成一次性访客协助码（15分钟）
              </button>
              {guestCreated && (
                <span className="badge" style={{ fontSize: 14, padding: "4px 10px" }}>
                  {guestCreated.code}
                </span>
              )}
            </div>
          )}
          <form onSubmit={(e) => void handleRedeemGuest(e)} style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
            <input
              type="text"
              value={guestRedeemServer}
              onChange={(e) => setGuestRedeemServer(e.currentTarget.value)}
              placeholder="Sidecar 地址"
              style={{ flex: "1 1 180px" }}
            />
            <input
              type="text"
              required
              value={guestRedeemCode}
              onChange={(e) => setGuestRedeemCode(e.currentTarget.value.toUpperCase())}
              placeholder="输入 8 位访客协助码"
              style={{ width: 170 }}
            />
            <button type="submit" className="primary-btn small" disabled={busy}>
              核销并连接
            </button>
          </form>
        </div>
      )}

      {vaultTarget && (
        <div
          className="card"
          style={{
            marginTop: 12,
            border: "1px solid var(--border)",
            background: "var(--surface-2, var(--surface))",
          }}
        >
          <div className="card-head">
            <strong>{vaultTarget.alias || vaultTarget.name} · 零知识锁屏解锁密码</strong>
            <button className="text-btn" onClick={() => setVaultTarget(null)}>关闭</button>
          </div>
          <p className="field-hint" style={{ marginBottom: 8 }}>
            密码仅加密保存在本机系统安全库（macOS 钥匙串 / Windows DPAPI），绝不上传到服务器；仅在校验对方 Noise 公钥后经 E2E 加密下发。
          </p>
          <form onSubmit={(e) => void handleVaultSave(e)} style={{ display: "grid", gap: 8, maxWidth: 420 }}>
            <input
              type="password"
              value={vaultPass}
              onChange={(e) => setVaultPass(e.currentTarget.value)}
              placeholder={
                vaultMap.has(vaultTarget.hostKey)
                  ? "留空保留现有密码，或输入新密码更新"
                  : "输入该被控端的系统登录密码 / PIN"
              }
              autoComplete="off"
            />
            <label style={{ display: "flex", gap: 8, alignItems: "center" }}>
              <input
                type="checkbox"
                checked={vaultAuto}
                onChange={(e) => setVaultAuto(e.currentTarget.checked)}
              />
              <span>连上检测到锁屏时自动解锁</span>
            </label>
            <label style={{ display: "flex", gap: 8, alignItems: "center" }}>
              <input
                type="checkbox"
                checked={vaultBio}
                onChange={(e) => setVaultBio(e.currentTarget.checked)}
              />
              <span>读取密码前需要本机 Touch ID / 系统身份验证（推荐）</span>
            </label>
            <div style={{ display: "flex", gap: 8 }}>
              <button type="submit" className="primary-btn small" disabled={busy}>保存</button>
              {vaultMap.has(vaultTarget.hostKey) && (
                <button
                  type="button"
                  className="danger-ghost small"
                  onClick={() => void handleVaultDelete()}
                >
                  清除已存密码
                </button>
              )}
            </div>
          </form>
        </div>
      )}
    </section>
  );
}
