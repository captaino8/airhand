// Isolated Phase 2 Home panel (UU-Remote–inspired cards): Account & Cloud Device Directory,
// Cross-Subnet WoL, Zero-Popup Local AES-256-GCM Unlock Vault, LAN Discovery, & Guest Codes.
import { useCallback, useEffect, useMemo, useState } from "react";
import { api } from "../lib/api";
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

function OsGlyph({ platform, os }: { platform?: string; os?: string }) {
  const key = `${platform ?? ""} ${os ?? ""}`.toLowerCase();
  if (key.includes("mac") || key.includes("darwin") || key.includes("ios")) {
    return (
      <svg width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
        <path d="M18.71 19.5c-.83 1.24-1.71 2.45-3.05 2.47-1.34.03-1.77-.79-3.29-.79-1.53 0-2 .77-3.27.82-1.31.05-2.3-1.32-3.14-2.53C4.25 17 2.94 12.45 4.7 9.39c.87-1.52 2.43-2.48 4.12-2.51 1.28-.02 2.5.87 3.29.87.78 0 2.26-1.07 3.81-.91.65.03 2.47.26 3.64 1.98-.09.06-2.17 1.28-2.15 3.81.03 3.02 2.65 4.03 2.68 4.04-.03.07-.42 1.44-1.38 2.83M15.97 6.33c.64-.78 1.08-1.86.96-2.94-.93.04-2.06.62-2.72 1.4-.58.68-1.1 1.79-.96 2.84 1.04.08 2.09-.52 2.72-1.3" />
      </svg>
    );
  }
  if (key.includes("win")) {
    return (
      <svg width="18" height="18" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
        <path d="M3 5.55 10.94 4.5v7.05H3V5.55Zm8.94-1.19L21 3v8.55h-9.06V4.36ZM3 12.45h7.94v7.05L3 18.45v-6Zm8.94 0H21V21l-9.06-1.36v-7.19Z" />
      </svg>
    );
  }
  return (
    <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <rect x="2.5" y="4" width="19" height="13" rx="2.5" />
      <path d="M8 20h8M12 17v3" />
    </svg>
  );
}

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

  const [registerMode, setRegisterMode] = useState(false);
  const [serverUrl, setServerUrl] = useState("");
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [inviteCode, setInviteCode] = useState("");

  const [vaultTarget, setVaultTarget] = useState<CloudDevice | null>(null);
  const [vaultPass, setVaultPass] = useState("");
  const [vaultAuto, setVaultAuto] = useState(true);
  const [vaultBio, setVaultBio] = useState(false);

  const [directInput, setDirectInput] = useState("");
  const [directCheck, setDirectCheck] = useState<DirectTargetCheck | null>(null);

  const [guestCreated, setGuestCreated] = useState<GuestCodeInfo | null>(null);
  const [guestRedeemCode, setGuestRedeemCode] = useState("");
  const [guestRedeemServer, setGuestRedeemServer] = useState("");

  const preset = useStore((s) => s.draft.preset);
  const codec = bestCodec(useStore((s) => s.decoders));

  const syncStoreServers = useCallback(async () => {
    if (!api.serverSettings) return;
    try {
      const [info, cfg] = await Promise.all([api.appInfo(), api.serverSettings.get()]);
      store.configureServers(info, cfg);
    } catch {
      // Best-effort UI sync; ServerPage also refreshes on open.
    }
  }, []);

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
      const key = d.groupName?.trim() || "我的云设备";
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
      await syncStoreServers();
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
      setMsg({ tone: "good", text: `已向 ${d.alias || d.name} 下发断开指令` });
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    }
  };

  const openVaultModal = (d: CloudDevice) => {
    const existing = vaultMap.get(d.hostKey);
    setVaultTarget(d);
    setVaultPass("");
    setVaultAuto(existing?.autoUnlock ?? true);
    setVaultBio(existing?.requireBiometric ?? false);
  };

  const handleVaultSave = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!vaultTarget) return;
    setBusy(true);
    setMsg(null);
    try {
      if (vaultPass.length > 0) {
        await phase2Api.vaultSave(vaultTarget.hostKey, vaultPass, vaultAuto, vaultBio);
      } else {
        await phase2Api.vaultUpdateFlags(vaultTarget.hostKey, vaultAuto, vaultBio);
      }
      setVaultPass("");
      setVaultTarget(null);
      setMsg({ tone: "good", text: "已加密保存到本机安全库（零弹窗自动解锁，绝不上传服务器）" });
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
    setMsg({ tone: "muted", text: "已清除该设备的本地解锁密码" });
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
        setMsg({ tone: "good", text: `一次性协助码 ${info.code} 已复制（15 分钟有效）` });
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

  const userInitial = status?.username ? status.username.slice(0, 1).toUpperCase() : "U";

  return (
    <section className="card devices custom-cloud-card" aria-label="云账号与局域网设备">
      <header className="custom-cloud-head">
        <div className="custom-cloud-title">
          <h2 className="card-title">云设备与发现</h2>
          {status?.signedIn && (
            <span className="custom-user-chip">
              <span className="custom-user-avatar">{userInitial}</span>
              <span>{status.username}</span>
            </span>
          )}
        </div>
        <div className="custom-cloud-controls">
          <div className="custom-seg" role="tablist" aria-label="云设备视图">
            <button
              type="button"
              role="tab"
              aria-selected={tab === "account"}
              className={`custom-seg-btn ${tab === "account" ? "active" : ""}`}
              onClick={() => setTab("account")}
            >
              云设备{devices.length > 0 ? ` (${devices.length})` : ""}
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={tab === "lan"}
              className={`custom-seg-btn ${tab === "lan" ? "active" : ""}`}
              onClick={() => setTab("lan")}
            >
              局域网{lanPeers.length > 0 ? ` (${lanPeers.length})` : ""}
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={tab === "guest"}
              className={`custom-seg-btn ${tab === "guest" ? "active" : ""}`}
              onClick={() => setTab("guest")}
            >
              访客协助
            </button>
          </div>
          <button type="button" className="ghost-btn small" onClick={() => void refreshAll()}>
            刷新
          </button>
          {status?.signedIn && (
            <button
              type="button"
              className="ghost-btn small"
              disabled={busy}
              onClick={() => {
                setBusy(true);
                setMsg(null);
                void phase2Api
                  .accountSyncRelays()
                  .then(async (list) => {
                    await syncStoreServers();
                    const primary = list.find((r) => r.isPrimary) ?? list[0];
                    setMsg({
                      tone: "good",
                      text: primary
                        ? `已同步中继配置（主中继：${primary.server}，共 ${list.length} 个）`
                        : "服务端暂未配置动态中继，继续使用当前中继",
                    });
                  })
                  .catch((err) => setMsg({ tone: "bad", text: `同步中继失败：${String(err)}` }))
                  .finally(() => setBusy(false));
              }}
            >
              同步中继
            </button>
          )}
          {status?.signedIn && (
            <button
              type="button"
              className="danger-ghost small"
              disabled={busy}
              onClick={() => void handleLogout()}
            >
              退出
            </button>
          )}
        </div>
      </header>

      {msg && (
        <div className={`alert ${msg.tone === "bad" ? "bad" : ""}`} role="status">
          <span className="alert-text">{msg.text}</span>
        </div>
      )}

      {tab === "account" && !status?.signedIn && (
        <form className="custom-well" onSubmit={(e) => void handleAuth(e)}>
          <div className="custom-form-grid one">
            <label className="field">
              <span className="field-label">账号服务地址</span>
              <input
                className="custom-input"
                type="text"
                required
                value={serverUrl}
                onChange={(e) => setServerUrl(e.currentTarget.value)}
                placeholder="https://your-server-ip"
              />
            </label>
          </div>
          <div className="custom-form-grid">
            <label className="field">
              <span className="field-label">邮箱或手机号</span>
              <input
                className="custom-input"
                type="text"
                required
                value={username}
                onChange={(e) => setUsername(e.currentTarget.value)}
                placeholder="如 13800138000 / name@example.com"
                autoComplete="username"
              />
            </label>
            <label className="field">
              <span className="field-label">密码</span>
              <input
                className="custom-input"
                type="password"
                required
                value={password}
                onChange={(e) => setPassword(e.currentTarget.value)}
                placeholder="至少 6 位"
                autoComplete={registerMode ? "new-password" : "current-password"}
              />
            </label>
          </div>
          {registerMode && (
            <label className="field">
              <span className="field-label">邀请码</span>
              <input
                className="custom-input"
                type="text"
                value={inviteCode}
                onChange={(e) => setInviteCode(e.currentTarget.value)}
                placeholder="服务端开启邀请注册时填写"
              />
            </label>
          )}
          <div className="custom-form-row">
            <button type="submit" className="primary-btn small" disabled={busy}>
              {registerMode ? "注册并登录" : "登录账号"}
            </button>
            <button type="button" className="text-btn" onClick={() => setRegisterMode((v) => !v)}>
              {registerMode ? "已有账号？去登录" : "首次使用？注册新账号"}
            </button>
          </div>
        </form>
      )}

      {tab === "account" && status?.signedIn && (
        <div style={{ display: "grid", gap: 16 }}>
          {grouped.length === 0 ? (
            <p className="field-hint">
              当前账号暂无绑定设备；每台登录同一账号的电脑会自动每 15 秒同步在线、锁屏状态与控制码。
            </p>
          ) : (
            grouped.map(([group, list]) => (
              <div key={group}>
                <div className="custom-group-title">
                  <span>{group}</span>
                  <span className="custom-group-count">{list.length}</span>
                </div>
                <ul className="uu-device-grid" role="list">
                  {list.map((d) => {
                    const savedVault = vaultMap.get(d.hostKey);
                    return (
                      <li key={d.id} className={`uu-device-card ${d.online ? "" : "offline"}`}>
                        <div className="uu-device-top">
                          <div className="uu-os-icon">
                            <OsGlyph platform={d.platform} os={d.os} />
                            <span className={`uu-os-dot ${d.online ? "live" : ""}`} />
                          </div>
                          <div className="uu-device-info">
                            <div className="uu-device-name-row">
                              <span className="uu-device-name" title={d.alias || d.name}>
                                {d.alias || d.name}
                              </span>
                            </div>
                            <span className="uu-device-sub">
                              {d.online ? fmtCode(d.controlCode) : "已离线"} · {d.os || d.platform}
                            </span>
                            {(d.locked || savedVault) && (
                              <div className="uu-badges">
                                {d.locked && <span className="custom-pill-tag warn">🔒 锁屏</span>}
                                {savedVault && (
                                  <span className="custom-pill-tag good">
                                    ⚡ {savedVault.autoUnlock ? "自动解锁" : "已存密码"}
                                  </span>
                                )}
                              </div>
                            )}
                          </div>
                        </div>
                        <div className="uu-device-foot">
                          {d.online ? (
                            <button
                              type="button"
                              className="uu-connect-btn"
                              onClick={() => connectDevice(d.controlCode, d.hostKey)}
                            >
                              远程桌面
                            </button>
                          ) : d.macAddrs.length > 0 ? (
                            <button
                              type="button"
                              className="uu-mini-btn"
                              disabled={busy}
                              onClick={() => void handleWake(d)}
                            >
                              远程唤醒
                            </button>
                          ) : (
                            <span className="uu-device-sub">离线</span>
                          )}
                          <div className="uu-icon-actions">
                            <button
                              type="button"
                              className="uu-mini-btn"
                              onClick={() => openVaultModal(d)}
                            >
                              {savedVault ? "解锁已设" : "解锁密码"}
                            </button>
                            {d.online && (
                              <button
                                type="button"
                                className="uu-mini-btn danger"
                                onClick={() => void handleKick(d)}
                              >
                                断开
                              </button>
                            )}
                          </div>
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
        <div style={{ display: "grid", gap: 14 }}>
          <form className="custom-form-row" onSubmit={(e) => void handleDirectProbe(e)}>
            <input
              className="custom-input"
              style={{ flex: 1, minWidth: 220 }}
              type="text"
              value={directInput}
              onChange={(e) => setDirectInput(e.currentTarget.value)}
              placeholder="局域网或 Tailscale 地址（如 192.168.1.50:4433 / 100.64.x.x:4433）"
            />
            <button type="submit" className="primary-btn small">探测直连</button>
          </form>
          {directCheck && (
            <div className="alert">
              <span className="alert-text">
                {directCheck.normalized}（{directCheck.kind}）· UDP 路由{directCheck.reachableUdp ? "可达" : "不可达"}
              </span>
            </div>
          )}
          {lanPeers.length === 0 ? (
            <p className="field-hint">
              正在监听同网段 UDP 4435 广播；同一局域网内运行 Airhand 的设备会自动出现在此处。
            </p>
          ) : (
            <ul className="uu-device-grid" role="list">
              {lanPeers.map((p) => (
                <li key={p.hostKey} className="uu-device-card">
                  <div className="uu-device-top">
                    <div className="uu-os-icon">
                      <OsGlyph platform={p.platform} os={p.os} />
                      <span className="uu-os-dot live" />
                    </div>
                    <div className="uu-device-info">
                      <div className="uu-device-name-row">
                        <span className="uu-device-name">{p.name}</span>
                      </div>
                      <span className="uu-device-sub">
                        {fmtCode(p.controlCode)} · {p.sourceIp}
                      </span>
                      {p.locked && (
                        <div className="uu-badges">
                          <span className="custom-pill-tag warn">🔒 锁屏</span>
                        </div>
                      )}
                    </div>
                  </div>
                  <div className="uu-device-foot">
                    <button
                      type="button"
                      className="uu-connect-btn"
                      onClick={() => connectDevice(p.controlCode, p.hostKey)}
                    >
                      直连桌面
                    </button>
                    <span className="uu-device-sub">{p.os || p.platform}</span>
                  </div>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}

      {tab === "guest" && (
        <div className="custom-well">
          {status?.signedIn && (
            <div className="custom-form-row">
              <button
                type="button"
                className="primary-btn small"
                disabled={busy}
                onClick={() => void handleCreateGuest()}
              >
                生成一次性协助码（15 分钟）
              </button>
              {guestCreated && (
                <span className="status-pill good">
                  <span className="dot" />
                  协助码：{guestCreated.code}
                </span>
              )}
            </div>
          )}
          <form className="custom-form-row" onSubmit={(e) => void handleRedeemGuest(e)}>
            <input
              className="custom-input"
              style={{ flex: 1, minWidth: 200 }}
              type="text"
              required
              value={guestRedeemServer}
              onChange={(e) => setGuestRedeemServer(e.currentTarget.value)}
              placeholder="对方账号服务地址"
            />
            <input
              className="custom-input"
              style={{ width: 170 }}
              type="text"
              required
              value={guestRedeemCode}
              onChange={(e) => setGuestRedeemCode(e.currentTarget.value.toUpperCase())}
              placeholder="输入 8 位协助码"
            />
            <button type="submit" className="primary-btn small" disabled={busy}>
              核销并连接
            </button>
          </form>
        </div>
      )}

      {vaultTarget && (
        <div className="custom-modal-backdrop" onClick={() => setVaultTarget(null)}>
          <form
            className="custom-modal"
            onClick={(e) => e.stopPropagation()}
            onSubmit={(e) => void handleVaultSave(e)}
          >
            <h3>锁屏自动解锁密码 · {vaultTarget.alias || vaultTarget.name}</h3>
            <p className="field-hint" style={{ margin: 0 }}>
              密码使用本机硬件密钥 AES-256-GCM 加密保存在本地（绑定设备 Noise 公钥，绝不上传服务器，不弹系统钥匙串弹窗）。
            </p>
            <input
              className="custom-input"
              type="password"
              autoFocus
              value={vaultPass}
              onChange={(e) => setVaultPass(e.currentTarget.value)}
              placeholder={
                vaultMap.has(vaultTarget.hostKey)
                  ? "留空保留现有密码，仅更新下方开关"
                  : "输入该被控端的系统登录密码"
              }
              autoComplete="off"
            />
            <div style={{ display: "grid", gap: 8 }}>
              <label className="custom-form-row" style={{ fontSize: "0.9rem" }}>
                <input type="checkbox" checked={vaultAuto} onChange={(e) => setVaultAuto(e.currentTarget.checked)} />
                <span>连上检测到锁屏时静默自动解锁（UU 远程同款）</span>
              </label>
              <label className="custom-form-row" style={{ fontSize: "0.86rem", color: "var(--text-2)" }}>
                <input type="checkbox" checked={vaultBio} onChange={(e) => setVaultBio(e.currentTarget.checked)} />
                <span>额外安全：解锁前要求本机 Touch ID / 机主验证（默认关闭）</span>
              </label>
            </div>
            <div className="custom-form-row" style={{ justifyContent: "flex-end" }}>
              {vaultMap.has(vaultTarget.hostKey) && (
                <button type="button" className="danger-ghost small" onClick={() => void handleVaultDelete()}>
                  清除已存密码
                </button>
              )}
              <button type="button" className="ghost-btn small" onClick={() => setVaultTarget(null)}>
                取消
              </button>
              <button
                type="submit"
                className="primary-btn small"
                disabled={busy || (!vaultPass && !vaultMap.has(vaultTarget.hostKey))}
              >
                保存
              </button>
            </div>
          </form>
        </div>
      )}
    </section>
  );
}
