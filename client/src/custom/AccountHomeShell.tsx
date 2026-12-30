// Modern Account-First Home Shell (left sidebar + workspace) for desktop Airhand.
// Keeps upstream ConnectCard / DeviceList / ThisDevice intact to minimize rebase conflicts.
import { LAN } from "../lib/lan";
import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { api, type HostState } from "../lib/api";
import { cancelConnect, fmtCode, hostAction, openSession, openTerminal, setSessionOverrides } from "../lib/actions";
import { overridesForCloud, type SessionOverrides } from "../lib/session-defaults";
import { bestCodec } from "../lib/codec";
import { requestsPairing } from "../lib/connection-form";
import { problemText } from "../lib/messages";
import { presetSettings } from "../lib/presets";
import { prefCode, resolveInitialQuality, store, useStore } from "../lib/store";
import { SessionOverrideFields, savedOverrides } from "../components/SessionDefaults";
import { markFilesOnlyLaunch } from "./phase3-api";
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
import {
  ingestCloudDevices,
  pullAccountPreferencesAndHydrate,
  setAccountSignedInForSync,
} from "./account-prefs-sync";

type NavKey = "devices" | "code" | "lan" | "host";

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

function maskAccount(raw: string): string {
  const s = raw.trim();
  if (/^1\d{10}$/.test(s)) return `${s.slice(0, 3)}****${s.slice(7)}`;
  const at = s.indexOf("@");
  if (at > 2) return `${s.slice(0, 2)}***${s.slice(at)}`;
  return s;
}

function isAuthExpiredError(err: unknown): boolean {
  const s = String(err);
  return /HTTP 401|invalid token|unauthorized|session expired/i.test(s);
}

function resolveKnownRelay(relayServer?: string | null): string | undefined {
  const { servers, selectedServer } = store.get();
  const hit = servers.find((s) => s.server === relayServer && s.server !== LAN);
  // 主页选着局域网直连时，云设备、访客码的控制码不能交给它：用主服务器
  return hit?.server ?? (selectedServer === LAN ? servers[0]?.server : undefined);
}

export function AccountHomeShell({
  host,
  showHost,
  connectNode,
  thisDeviceNode,
  recentNode,
}: {
  host: HostState | null;
  showHost: boolean;
  connectNode: ReactNode;
  thisDeviceNode: ReactNode;
  recentNode: ReactNode;
}) {
  const [nav, setNav] = useState<NavKey>("devices");
  const [status, setStatus] = useState<AccountStatus | null>(null);
  const [devices, setDevices] = useState<CloudDevice[]>([]);
  const [vaultMap, setVaultMap] = useState<Map<string, VaultEntryMeta>>(new Map());
  const [lanPeers, setLanPeers] = useState<LanPeer[]>([]);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ tone: "good" | "bad" | "muted"; text: string } | null>(null);
  const [searchQuery, setSearchQuery] = useState("");
  const [onlineOnly, setOnlineOnly] = useState(false);
  const [compactView, setCompactView] = useState(() => {
    try {
      return localStorage.getItem("airhand.devices.compact") === "1";
    } catch {
      return false;
    }
  });
  const toggleCompactView = (next: boolean) => {
    setCompactView(next);
    try {
      localStorage.setItem("airhand.devices.compact", next ? "1" : "0");
    } catch {
      // ignore ephemeral storage failures
    }
  };
  const [recentOpen, setRecentOpen] = useState(false);
  const [copiedCode, setCopiedCode] = useState(false);

  // Account auth form (server URL collapsed by default for clean modern login)
  const [registerMode, setRegisterMode] = useState(false);
  const [serverUrl, setServerUrl] = useState("");
  const [showServerInput, setShowServerInput] = useState(false);
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [showAuthPass, setShowAuthPass] = useState(false);
  const [inviteCode, setInviteCode] = useState("");

  // Auto-unlock badge popover modal (toggle or forget only — passwords are entered on lock screen!)
  const [vaultManageTarget, setVaultManageTarget] = useState<CloudDevice | null>(null);

  // Device edit modal (rename alias, group, or delete stale offline device)
  const [editTarget, setEditTarget] = useState<CloudDevice | null>(null);
  const [editAlias, setEditAlias] = useState("");
  const [editGroup, setEditGroup] = useState("");
  const [editSession, setEditSession] = useState<SessionOverrides | null>(null);

  // In-app account password change modal
  const [pwdModalOpen, setPwdModalOpen] = useState(false);
  const [curAccountPwd, setCurAccountPwd] = useState("");
  const [newAccountPwd, setNewAccountPwd] = useState("");
  const [confirmAccountPwd, setConfirmAccountPwd] = useState("");
  const [pwdErr, setPwdErr] = useState<string | null>(null);

  // LAN direct probe & Guest code state
  const [directInput, setDirectInput] = useState("");
  const [directCheck, setDirectCheck] = useState<DirectTargetCheck | null>(null);
  const [guestCreated, setGuestCreated] = useState<GuestCodeInfo | null>(null);
  const [guestRedeemCode, setGuestRedeemCode] = useState("");
  const [guestRedeemServer, setGuestRedeemServer] = useState("");
  const [showHostAssistCode, setShowHostAssistCode] = useState(false);

  // In-page Assist Code modal (never kicks user away from My Devices / LAN!)
  const [assistPrompt, setAssistPrompt] = useState<{
    code: string;
    name: string;
    hostKey?: string;
    relayServer?: string;
    filesOnly: boolean;
    terminal: boolean;
    sameAccount: boolean;
    reason: string;
  } | null>(null);
  const [assistCodeInput, setAssistCodeInput] = useState("");

  const lastAttemptRef = useRef<{
    code: string;
    name: string;
    hostKey?: string;
    relayServer?: string;
    filesOnly: boolean;
    terminal: boolean;
    sameAccount: boolean;
    retried: boolean;
  } | null>(null);
  const retryTimerRef = useRef<number | null>(null);

  const preset = useStore((s) => s.draft.preset);
  const draftBusy = useStore((s) => s.draft.busy);
  const draftCode = useStore((s) => s.draft.code);
  const draftError = useStore((s) => s.draft.error);
  const decoders = useStore((s) => s.decoders);
  const codec = bestCodec(decoders);
  const localDevicesCount = useStore((s) => s.devices.length);
  const openSessions = useStore((s) => s.sessions);
  const appInfo = useStore((s) => s.app);
  const updateState = useStore((s) => s.update);
  const lastHandledErrorRef = useRef<typeof draftError>(null);

  useEffect(() => {
    return () => {
      if (retryTimerRef.current !== null) window.clearTimeout(retryTimerRef.current);
    };
  }, []);

  // Same-account direct connect: auto-retry once if target host hasn't synced the latest login heartbeat yet;
  // otherwise open an in-page Assist Code modal (e.g. older host build or cross-account LAN device) without leaving the page.
  useEffect(() => {
    if (!draftError || draftError === lastHandledErrorRef.current) return;
    lastHandledErrorRef.current = draftError;
    if (nav === "code") return;

    const attempt = lastAttemptRef.current;
    // 局域网直连的配对码、地址和这里记着的上一台设备无关：到连接表单里输入
    if (requestsPairing(draftError.kind) && store.get().selectedServer === LAN) {
      setNav("code");
      return;
    }
    if (requestsPairing(draftError.kind)) {
      if (
        draftError.kind === "pairingRequired" &&
        attempt &&
        attempt.sameAccount &&
        !attempt.retried &&
        attempt.code === draftCode
      ) {
        attempt.retried = true;
        setMsg({ tone: "muted", text: "正在同步同账号信任凭证，自动重试连接…" });
        if (retryTimerRef.current !== null) window.clearTimeout(retryTimerRef.current);
        retryTimerRef.current = window.setTimeout(() => {
          retryTimerRef.current = null;
          if (attempt.terminal) {
            void openTerminal(attempt.code, {
              server: resolveKnownRelay(attempt.relayServer),
              hostKey: attempt.hostKey,
            });
          } else {
            const server = resolveKnownRelay(attempt.relayServer);
            const relay = server || store.get().selectedServer || store.get().servers[0]?.server || "";
            const existing = store
              .get()
              .devices.find(
                (d) =>
                  d.server === relay &&
                  (d.code === attempt.code ||
                    (!!attempt.hostKey && attempt.hostKey.length === 64 && d.hostKey === attempt.hostKey)),
              );
            const q = resolveInitialQuality(existing?.quality, store.get().draft.preset, store.get().decoders);
            if (attempt.filesOnly) {
              markFilesOnlyLaunch(attempt.code);
              void openSession(attempt.code, { ...q, videoPaused: true }, { server, hostKey: attempt.hostKey, mode: "desktop" });
            } else {
              void openSession(attempt.code, q, { server, hostKey: attempt.hostKey, mode: "desktop" });
            }
          }
        }, 2200);
        return;
      }

      const reason =
        draftError.kind === "hostKeyChanged"
          ? "对方设备重装或身份已变化，请输入对方的 6 位协助码重新确认"
          : draftError.kind === "pairingFailed"
            ? "协助码不正确，请核对对方屏幕上的 6 位协助码后重试"
            : attempt?.sameAccount
              ? "对方客户端版本较旧，尚未升级同账号免协助码直连；升级后即可直接连，现在可先输入对方的 6 位协助码连接"
              : "连接非同账号设备需要输入对方的 6 位协助码";

      setAssistCodeInput("");
      setAssistPrompt({
        code: attempt?.code ?? draftCode,
        name: attempt?.name ?? fmtCode(draftCode),
        hostKey: draftError.kind === "hostKeyChanged" ? undefined : attempt?.hostKey,
        relayServer: attempt?.relayServer,
        filesOnly: attempt?.filesOnly ?? false,
        terminal: attempt?.terminal ?? false,
        sameAccount: attempt?.sameAccount ?? false,
        reason,
      });
      setMsg(null);
    } else {
      setMsg({ tone: "bad", text: problemText(draftError) });
    }
  }, [draftError, draftCode, nav]);

  const syncStoreServers = useCallback(async () => {
    if (!api.serverSettings) return;
    try {
      const [info, cfg] = await Promise.all([api.appInfo(), api.serverSettings.get()]);
      store.configureServers(info, cfg);
    } catch {
      // Best-effort UI sync; ServerPage also refreshes on open.
    }
  }, []);

  const refreshAll = useCallback(async (silent = false) => {
    if (!isDesktopCustomAvailable()) return;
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
        setAccountSignedInForSync(true);
        try {
          const list = await phase2Api.accountDevices();
          setDevices(list);
          ingestCloudDevices(list);
        } catch (err) {
          // P1 #6: Auto-recover cleanly if the account token expired (HTTP 401).
          if (isAuthExpiredError(err)) {
            setAccountSignedInForSync(false);
            const next = await phase2Api.accountLogout().catch(() => ({
              signedIn: false,
              serverUrl: st.serverUrl,
              username: null,
              deviceId: null,
            }));
            setStatus(next);
            setDevices([]);
            setMsg({ tone: "bad", text: "账号登录状态已过期，请重新登录" });
          } else {
            throw err;
          }
        }
      } else {
        setAccountSignedInForSync(false);
        setDevices([]);
      }
    } catch (e) {
      if (!silent) {
        setMsg({ tone: "bad", text: String(e) });
      }
    }
  }, []);

  useEffect(() => {
    void refreshAll(true);
    const timer = window.setInterval(() => void refreshAll(true), 15_000);
    return () => window.clearInterval(timer);
  }, [refreshAll]);

  useEffect(() => {
    if (!editTarget && !vaultManageTarget && !assistPrompt && !pwdModalOpen) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      setEditTarget(null);
      setVaultManageTarget(null);
      setAssistPrompt(null);
      setPwdModalOpen(false);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [editTarget, vaultManageTarget, assistPrompt, pwdModalOpen]);

  useEffect(() => {
    if (!copiedCode) return;
    const t = window.setTimeout(() => setCopiedCode(false), 1600);
    return () => window.clearTimeout(t);
  }, [copiedCode]);

  const isSelfDevice = useCallback(
    (d: CloudDevice): boolean => {
      if (status?.deviceId && d.id === status.deviceId) return true;
      if (host?.code && d.online && d.controlCode === host.code) return true;
      return false;
    },
    [status?.deviceId, host?.code],
  );

  // P1 #5: Filter by search query + online-only toggle + sort online first, remote devices before self, then name.
  const grouped = useMemo(() => {
    const q = searchQuery.trim().toLowerCase();
    const filtered = devices.filter((d) => {
      if (onlineOnly && !d.online) return false;
      if (!q) return true;
      const hay = `${d.alias ?? ""} ${d.name} ${d.groupName ?? ""} ${d.os} ${d.platform} ${d.controlCode}`.toLowerCase();
      return hay.includes(q);
    });

    const groups = new Map<string, CloudDevice[]>();
    for (const d of filtered) {
      const key = d.groupName?.trim() || "我的云设备";
      const arr = groups.get(key) ?? [];
      arr.push(d);
      groups.set(key, arr);
    }
    for (const list of groups.values()) {
      list.sort((a, b) => {
        if (a.online !== b.online) return a.online ? -1 : 1;
        const aSelf = isSelfDevice(a);
        const bSelf = isSelfDevice(b);
        if (aSelf !== bSelf) return aSelf ? 1 : -1;
        return (a.alias || a.name).localeCompare(b.alias || b.name, "zh-CN");
      });
    }
    return [...groups.entries()];
  }, [devices, searchQuery, onlineOnly, isSelfDevice]);

  const onlineCloudCount = useMemo(() => devices.filter((d) => d.online).length, [devices]);
  const cloudHostKeys = useMemo(() => new Set(devices.map((d) => d.hostKey.toLowerCase())), [devices]);

  // Connect to a cloud or LAN device, forwarding `hostKey` so same-account devices authenticate via 1-RTT Noise_IK
  // with zero pairing/assist code prompt, while preserving each device's saved quality settings.
  const connectDevice = (
    code: string,
    hostKey?: string,
    relayServer?: string,
    filesOnly = false,
    meta?: { name?: string; sameAccount?: boolean; pairing?: string | null; viewOnly?: boolean },
  ) => {
    if (!code || code.length !== 6) {
      setMsg({ tone: "bad", text: "该设备暂无有效 6 位控制码（可能离线）" });
      return;
    }
    if (retryTimerRef.current !== null) {
      window.clearTimeout(retryTimerRef.current);
      retryTimerRef.current = null;
    }
    setMsg(null);
    const sameAccount =
      meta?.sameAccount ??
      Boolean(status?.signedIn && hostKey && cloudHostKeys.has(hostKey.toLowerCase()));
    lastAttemptRef.current = {
      code,
      name: meta?.name || fmtCode(code),
      hostKey,
      relayServer,
      filesOnly,
      terminal: false,
      sameAccount,
      retried: false,
    };
    const server = resolveKnownRelay(relayServer);
    const relay = server || store.get().selectedServer || store.get().servers[0]?.server || "";
    const existing = store
      .get()
      .devices.find(
        (d) =>
          d.server === relay &&
          (d.code === code || (!!hostKey && hostKey.length === 64 && d.hostKey === hostKey)),
      );
    if (hostKey && hostKey.length === 64 && existing && !existing.hostKey) {
      existing.hostKey = hostKey;
    }
    const q = resolveInitialQuality(existing?.quality, preset, decoders, hostKey, prefCode(relay, code));
    if (filesOnly) {
      markFilesOnlyLaunch(code);
      void openSession(
        code,
        { ...q, videoPaused: true },
        { server, hostKey, pairing: meta?.pairing, mode: "desktop" },
      );
    } else {
      void openSession(code, q, {
        server,
        hostKey,
        pairing: meta?.pairing,
        mode: meta?.viewOnly ? "viewOnly" : "desktop",
      });
    }
  };

  const connectTerminalDevice = (
    code: string,
    hostKey?: string,
    relayServer?: string,
    meta?: { name?: string; sameAccount?: boolean; pairing?: string | null },
  ) => {
    if (!code || code.length !== 6) {
      setMsg({ tone: "bad", text: "该设备暂无有效 6 位控制码（可能离线）" });
      return;
    }
    setMsg(null);
    const sameAccount =
      meta?.sameAccount ??
      Boolean(status?.signedIn && hostKey && cloudHostKeys.has(hostKey.toLowerCase()));
    lastAttemptRef.current = {
      code,
      name: meta?.name || fmtCode(code),
      hostKey,
      relayServer,
      filesOnly: false,
      terminal: true,
      sameAccount,
      retried: false,
    };
    void openTerminal(code, {
      server: resolveKnownRelay(relayServer),
      hostKey,
      pairing: meta?.pairing,
    });
  };

  const handleSubmitAssistCode = (e: React.FormEvent) => {
    e.preventDefault();
    if (!assistPrompt) return;
    const digits = assistCodeInput.replace(/\D/g, "");
    if (digits.length !== 6) {
      setMsg({ tone: "bad", text: "请输入完整的 6 位数字协助码" });
      return;
    }
    const target = assistPrompt;
    setAssistPrompt(null);
    setAssistCodeInput("");
    if (target.terminal) {
      connectTerminalDevice(target.code, undefined, target.relayServer, {
        name: target.name,
        sameAccount: false,
        pairing: digits,
      });
    } else {
      connectDevice(target.code, undefined, target.relayServer, target.filesOnly, {
        name: target.name,
        sameAccount: false,
        pairing: digits,
      });
    }
  };

  const handleAuth = async (e: React.FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setMsg(null);
    try {
      const targetUrl = serverUrl.trim() || status?.serverUrl || "";
      const next = registerMode
        ? await phase2Api.accountRegister(targetUrl, username, password, inviteCode)
        : await phase2Api.accountLogin(targetUrl, username, password);
      setStatus(next);
      setPassword("");
      await syncStoreServers();
      await pullAccountPreferencesAndHydrate();
      setMsg({ tone: "good", text: `欢迎回来，${next.username}` });
      await refreshAll();
      // P0 #2: Pick up the immediate post-login heartbeat within ~1.2s so this machine appears right away.
      window.setTimeout(() => void refreshAll(), 1200);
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
      setAccountSignedInForSync(false);
      store.applyHydratedAccountPrefs({ signedIn: false });
      setStatus(next);
      setDevices([]);
      setSearchQuery("");
      setMsg({ tone: "muted", text: "已退出账号登录" });
    } finally {
      setBusy(false);
    }
  };

  const handleChangeAccountPassword = async (e: React.FormEvent) => {
    e.preventDefault();
    setPwdErr(null);
    if (newAccountPwd.length < 6) {
      setPwdErr("新密码至少需要 6 位字符");
      return;
    }
    if (newAccountPwd !== confirmAccountPwd) {
      setPwdErr("两次输入的新密码不一致");
      return;
    }
    setBusy(true);
    try {
      await phase2Api.accountChangePassword(curAccountPwd, newAccountPwd);
      setCurAccountPwd("");
      setNewAccountPwd("");
      setConfirmAccountPwd("");
      setPwdModalOpen(false);
      setMsg({ tone: "good", text: "账号登录密码已修改" });
    } catch (err) {
      setPwdErr(String(err));
    } finally {
      setBusy(false);
    }
  };

  const handleSyncRelays = async () => {
    setBusy(true);
    setMsg(null);
    try {
      const list = await phase2Api.accountSyncRelays();
      await syncStoreServers();
      const primary = list.find((r) => r.isPrimary) ?? list[0];
      setMsg({
        tone: "good",
        text: primary
          ? `已同步中继配置（主中继：${primary.server}，共 ${list.length} 个）`
          : "服务端暂未配置动态中继，继续使用当前中继",
      });
    } catch (err) {
      setMsg({ tone: "bad", text: `同步中继失败：${String(err)}` });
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
    if (!window.confirm(`确认向「${d.alias || d.name}」下发远程断开指令吗？`)) return;
    try {
      await phase2Api.accountKickDevice(d.id);
      setMsg({ tone: "good", text: `已向 ${d.alias || d.name} 下发断开指令` });
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    }
  };

  const openEditModal = (d: CloudDevice) => {
    setEditTarget(d);
    setEditAlias(d.alias ?? "");
    setEditGroup(d.groupName ?? "");
    setEditSession(null);
  };

  const handleSaveDeviceMeta = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!editTarget) return;
    setBusy(true);
    setMsg(null);
    try {
      await phase2Api.accountPatchDevice(
        editTarget.id,
        editAlias.trim(),
        editGroup.trim(),
        editSession && { desktop: { session: overridesForCloud(editSession) } },
      );
      if (editSession) setSessionOverrides(editTarget.hostKey, null, editSession);
      setEditTarget(null);
      setMsg({ tone: "good", text: "设备设置已更新" });
      await refreshAll();
    } catch (err) {
      setMsg({ tone: "bad", text: `更新设备信息失败：${String(err)}` });
    } finally {
      setBusy(false);
    }
  };

  const handleDeleteDevice = async (d: CloudDevice) => {
    if (!window.confirm(`确认从云端设备列表移除「${d.alias || d.name}」吗？`)) return;
    setBusy(true);
    setMsg(null);
    try {
      await phase2Api.accountDeleteDevice(d.id);
      setEditTarget(null);
      setMsg({ tone: "muted", text: `已从云端列表移除「${d.alias || d.name}」` });
      await refreshAll();
    } catch (err) {
      setMsg({ tone: "bad", text: `移除设备失败：${String(err)}` });
    } finally {
      setBusy(false);
    }
  };

  const handleVaultToggle = async (d: CloudDevice, autoUnlock: boolean, requireBiometric: boolean) => {
    setBusy(true);
    try {
      await phase2Api.vaultUpdateFlags(d.hostKey, autoUnlock, requireBiometric);
      await refreshAll();
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    } finally {
      setBusy(false);
    }
  };

  const handleVaultDelete = async (d: CloudDevice) => {
    setBusy(true);
    try {
      await phase2Api.vaultDelete(d.hostKey);
      setVaultManageTarget(null);
      setMsg({ tone: "muted", text: `已清除「${d.alias || d.name}」记住的解锁密码` });
      await refreshAll();
    } catch (err) {
      setMsg({ tone: "bad", text: String(err) });
    } finally {
      setBusy(false);
    }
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
      void openSession(info.controlCode, presetSettings(preset, codec ?? "h264"), {
        server: resolveKnownRelay(info.relayServer),
        mode: "desktop",
        pairing: info.pairingCode ?? undefined,
      });
    } catch (err) {
      setMsg({ tone: "bad", text: `协助码无效或已使用：${String(err)}` });
    } finally {
      setBusy(false);
    }
  };

  const copyHostCode = async () => {
    if (!host?.code) return;
    try {
      await navigator.clipboard.writeText(host.code);
      setCopiedCode(true);
    } catch {
      setMsg({ tone: "bad", text: "复制本机控制码失败" });
    }
  };

  const hostOnline = host?.runtime === "running" && host.server.state === "connected" && !!host.code;
  const hostHasIssue =
    host?.runtime === "stopped" ||
    Boolean(host?.permissions && (!host.viewOnly || host.permissions.screen));
  const controlledCount = host?.runtime === "running" ? host.controllers.length : 0;
  const userInitial = status?.username ? status.username.slice(0, 1).toUpperCase() : "U";
  const manageVault = vaultManageTarget ? vaultMap.get(vaultManageTarget.hostKey) : null;

  return (
    <div className="ah-shell">
      <aside className="ah-sidebar" aria-label="主导航">
        <div
          className={`ah-account-box ${status?.signedIn ? "signed" : ""}`}
          onClick={() => {
            if (!status?.signedIn) setNav("devices");
          }}
          role={!status?.signedIn ? "button" : undefined}
          tabIndex={!status?.signedIn ? 0 : undefined}
        >
          <div className="ah-account-row">
            <span className={`ah-account-avatar ${status?.signedIn ? "live" : ""}`}>
              {status?.signedIn ? userInitial : (
                <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
                  <path d="M20 21a8 8 0 0 0-16 0" />
                  <circle cx="12" cy="7" r="4" />
                </svg>
              )}
            </span>
            <div className="ah-account-meta">
              <div className="ah-account-name" title={status?.username || "登录云账号"}>
                {status?.signedIn ? maskAccount(status.username ?? "") : "登录云账号"}
              </div>
              <div className="ah-account-sub">
                {status?.signedIn
                  ? `${onlineCloudCount}/${devices.length} 台设备在线`
                  : "同步名下设备与自动解锁"}
              </div>
            </div>
          </div>
          {status?.signedIn && (
            <div className="ah-account-actions">
              <button
                type="button"
                className="ah-mini-btn"
                disabled={busy}
                title="从账号服务端拉取最新中继配置"
                onClick={() => void handleSyncRelays()}
              >
                同步
              </button>
              <button
                type="button"
                className="ah-mini-btn"
                disabled={busy}
                title="修改当前云账号登录密码"
                onClick={() => {
                  setPwdErr(null);
                  setCurAccountPwd("");
                  setNewAccountPwd("");
                  setConfirmAccountPwd("");
                  setPwdModalOpen(true);
                }}
              >
                改密码
              </button>
              <button
                type="button"
                className="ah-mini-btn danger"
                disabled={busy}
                onClick={() => void handleLogout()}
              >
                退出
              </button>
            </div>
          )}
        </div>

        <nav className="ah-nav" aria-label="功能分类">
          <button
            type="button"
            className={`ah-nav-item ${nav === "devices" ? "active" : ""}`}
            aria-current={nav === "devices" ? "page" : undefined}
            onClick={() => setNav("devices")}
          >
            <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
              <rect x="2" y="3" width="20" height="14" rx="2" />
              <path d="M8 21h8M12 17v4" />
            </svg>
            <span>我的设备</span>
            {status?.signedIn && devices.length > 0 && (
              <span className="ah-nav-badge">{devices.length}</span>
            )}
          </button>

          <button
            type="button"
            className={`ah-nav-item ${nav === "code" ? "active" : ""}`}
            aria-current={nav === "code" ? "page" : undefined}
            onClick={() => setNav("code")}
          >
            <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
              <path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71" />
              <path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71" />
            </svg>
            <span>远程协助</span>
          </button>

          <button
            type="button"
            className={`ah-nav-item ${nav === "lan" ? "active" : ""}`}
            aria-current={nav === "lan" ? "page" : undefined}
            onClick={() => setNav("lan")}
          >
            <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
              <path d="M5 12.55a11 11 0 0 1 14.08 0" />
              <path d="M1.42 9a16 16 0 0 1 21.16 0" />
              <path d="M8.53 16.11a6 6 0 0 1 6.95 0" />
              <circle cx="12" cy="20" r="1" />
            </svg>
            <span>局域网发现</span>
            {lanPeers.length > 0 && <span className="ah-nav-badge">{lanPeers.length}</span>}
          </button>

          {showHost && (
            <button
              type="button"
              className={`ah-nav-item ${nav === "host" ? "active" : ""}`}
              aria-current={nav === "host" ? "page" : undefined}
              onClick={() => setNav("host")}
            >
              <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
                <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10" />
              </svg>
              <span>本机与安全</span>
              {controlledCount > 0 ? (
                <span className="ah-nav-badge live">{controlledCount}</span>
              ) : hostHasIssue ? (
                <span className="ah-nav-dot warn" title="本机权限或服务待处理" />
              ) : null}
            </button>
          )}
        </nav>

        {showHost && (
          <div className="ah-host-mini">
            <button
              type="button"
              className="ah-host-mini-head"
              onClick={() => setNav("host")}
              title="查看本机控制码与被控状态"
            >
              <span className={`ah-mini-dot ${hostOnline ? "live" : hostHasIssue ? "warn" : ""}`} />
              <span className="ah-host-mini-label">
                {controlledCount > 0
                  ? `正被 ${controlledCount} 台控制`
                  : hostOnline
                    ? "本机在线"
                    : hostHasIssue
                      ? "本机待授权"
                      : "本机连接中"}
              </span>
            </button>
            <div className="ah-host-mini-code-row">
              <span className="ah-host-mini-code">
                {host?.code ? fmtCode(host.code) : "––– –––"}
              </span>
              <button
                type="button"
                className="ah-mini-btn"
                disabled={!host?.code}
                onClick={() => void copyHostCode()}
              >
                {copiedCode ? "已复制" : "复制"}
              </button>
            </div>
          </div>
        )}

        {appInfo?.version && (
          <button
            type="button"
            className={`ah-sidebar-ver ${updateState?.state === "available" ? "has-update" : ""}`}
            title={updateState?.state === "available" ? `发现新版本 v${updateState.release.version}，点击立即更新` : "查看版本与检查更新"}
            onClick={() => {
              store.openSettings(updateState?.enabled ? "updates" : "about");
              if (updateState?.enabled && (updateState.state === "idle" || updateState.state === "upToDate" || updateState.state === "failed")) {
                void api.updates?.check();
              }
            }}
          >
            <span className="ah-ver-text">v{appInfo.version}</span>
            {updateState?.state === "available" ? (
              <span className="ah-ver-pill">新版本 {updateState.release.version}</span>
            ) : updateState?.enabled ? (
              <span className="ah-ver-sub">检查更新</span>
            ) : null}
          </button>
        )}
      </aside>

      <section className="ah-workspace">
        {draftBusy && nav !== "code" && (
          <div className="alert" role="status">
            <span className="spinner tiny" />
            <span className="alert-text">正在连接 {fmtCode(draftCode)}…</span>
            <button type="button" className="text-btn" onClick={() => cancelConnect()}>
              取消
            </button>
          </div>
        )}

        {msg && (
          <div className={`alert ${msg.tone === "bad" ? "bad" : ""}`} role="status">
            <span className="alert-text">{msg.text}</span>
            <button type="button" className="text-btn" onClick={() => setMsg(null)}>
              关闭
            </button>
          </div>
        )}

        {nav === "devices" && !status?.signedIn && (
          <div className="ah-auth-stage">
            <form className="ah-auth-card" onSubmit={(e) => void handleAuth(e)}>
              <div className="ah-auth-head">
                <div className="ah-auth-icon" aria-hidden="true">
                  <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
                    <rect x="2" y="3" width="20" height="14" rx="2" />
                    <path d="M8 21h8M12 17v4" />
                  </svg>
                </div>
                <h1 className="ah-auth-title">
                  {registerMode ? "注册 Airhand 账号" : "登录 Airhand 账号"}
                </h1>
                <p className="ah-auth-sub">
                  登录同一账号即可管理名下全部设备，支持一键远程桌面、远程唤醒与锁屏自动解锁
                </p>
              </div>

              <div className="ah-auth-fields">
                <label className="field">
                  <span className="field-label">手机号或邮箱</span>
                  <input
                    className="custom-input"
                    type="text"
                    required
                    autoFocus
                    value={username}
                    onChange={(e) => setUsername(e.currentTarget.value)}
                    placeholder="如 13800138000 / name@example.com"
                    autoComplete="username"
                  />
                </label>

                <label className="field">
                  <span className="field-label">密码</span>
                  <div className="ah-pass-wrap">
                    <input
                      className="custom-input"
                      type={showAuthPass ? "text" : "password"}
                      required
                      value={password}
                      onChange={(e) => setPassword(e.currentTarget.value)}
                      placeholder="至少 6 位"
                      autoComplete={registerMode ? "new-password" : "current-password"}
                    />
                    <button
                      type="button"
                      className="ah-pass-eye"
                      tabIndex={-1}
                      title={showAuthPass ? "隐藏密码" : "显示密码"}
                      onClick={() => setShowAuthPass((v) => !v)}
                    >
                      {showAuthPass ? "隐藏" : "显示"}
                    </button>
                  </div>
                </label>

                {registerMode && (
                  <label className="field">
                    <span className="field-label">邀请码（可选）</span>
                    <input
                      className="custom-input"
                      type="text"
                      value={inviteCode}
                      onChange={(e) => setInviteCode(e.currentTarget.value)}
                      placeholder="服务端开启邀请注册时填写"
                    />
                  </label>
                )}

                {showServerInput ? (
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
                ) : (
                  <div className="ah-server-inline">
                    <span>账号服务：{serverUrl || status?.serverUrl || "未配置"}</span>
                    <button
                      type="button"
                      className="text-btn"
                      onClick={() => setShowServerInput(true)}
                    >
                      修改
                    </button>
                  </div>
                )}
              </div>

              <button type="submit" className="ah-auth-submit" disabled={busy}>
                {busy ? "处理中…" : registerMode ? "注册并登录" : "立即登录"}
              </button>

              <div className="ah-auth-foot">
                <button
                  type="button"
                  className="text-btn"
                  onClick={() => setRegisterMode((v) => !v)}
                >
                  {registerMode ? "已有账号？去登录" : "首次使用？注册新账号"}
                </button>
                <button
                  type="button"
                  className="text-btn"
                  onClick={() => setNav("code")}
                >
                  暂不登录，使用远程协助（控制码）→
                </button>
              </div>
            </form>
          </div>
        )}

        {nav === "devices" && status?.signedIn && (
          <div className="ah-pane">
            <header className="ah-pane-head">
              <div>
                <h1 className="ah-pane-title">我的设备</h1>
                <p className="ah-pane-desc">
                  同账号设备免协助码一键直连 · 在线 {onlineCloudCount} / 共 {devices.length} 台 · 锁屏可在连接后自动记住解锁
                </p>
              </div>
              <div className="custom-form-row">
                {devices.length >= 2 && (
                  <div className="custom-seg" role="group" aria-label="设备状态筛选">
                    <button
                      type="button"
                      className={`custom-seg-btn ${!onlineOnly ? "active" : ""}`}
                      onClick={() => setOnlineOnly(false)}
                    >
                      全部 ({devices.length})
                    </button>
                    <button
                      type="button"
                      className={`custom-seg-btn ${onlineOnly ? "active" : ""}`}
                      onClick={() => setOnlineOnly(true)}
                    >
                      在线 ({onlineCloudCount})
                    </button>
                  </div>
                )}
                {devices.length >= 2 && (
                  <div className="custom-seg" role="group" aria-label="列表密度">
                    <button
                      type="button"
                      className={`custom-seg-btn ${!compactView ? "active" : ""}`}
                      onClick={() => toggleCompactView(false)}
                      title="标准卡片视图"
                    >
                      卡片
                    </button>
                    <button
                      type="button"
                      className={`custom-seg-btn ${compactView ? "active" : ""}`}
                      onClick={() => toggleCompactView(true)}
                      title="紧凑列表视图（适合设备较多时快速浏览）"
                    >
                      紧凑
                    </button>
                  </div>
                )}
                {devices.length >= 2 && (
                  <search className="device-search ah-search-box">
                    <input
                      type="search"
                      value={searchQuery}
                      onChange={(e) => setSearchQuery(e.currentTarget.value)}
                      placeholder="搜索设备 / 分组 / 码…"
                      aria-label="搜索云设备"
                      onKeyDown={(e) => {
                        if (e.key === "Escape") setSearchQuery("");
                      }}
                    />
                  </search>
                )}
                <button type="button" className="ghost-btn small" onClick={() => setNav("code")}>
                  + 远程协助
                </button>
                <button type="button" className="ghost-btn small" onClick={() => void refreshAll()}>
                  刷新
                </button>
              </div>
            </header>

            {grouped.length === 0 ? (
              <div className="custom-well" style={{ textAlign: "center", padding: "32px 20px" }}>
                {searchQuery ? (
                  <>
                    <div style={{ fontWeight: 600 }}>没有匹配的设备</div>
                    <button type="button" className="text-btn" onClick={() => setSearchQuery("")}>
                      清空搜索词
                    </button>
                  </>
                ) : (
                  <>
                    <div style={{ fontWeight: 600 }}>当前账号还没有其他设备上线</div>
                    <p className="field-hint" style={{ margin: 0 }}>
                      在另一台 Mac 或 Windows 上登录同一账号后，设备会自动出现在这里，点一下就能连。
                    </p>
                  </>
                )}
              </div>
            ) : (
              <div style={{ display: "grid", gap: 18 }}>
                {grouped.map(([group, list]) => (
                  <div key={group}>
                    <div className="custom-group-title">
                      <span>{group}</span>
                      <span className="custom-group-count">{list.length}</span>
                    </div>
                    <ul className={`ah-device-grid ${compactView ? "compact" : ""}`} role="list">
                      {list.map((d) => {
                        const savedVault = vaultMap.get(d.hostKey);
                        const self = isSelfDevice(d);
                        const connectingThis = draftBusy && draftCode === d.controlCode;
                        const liveSession = openSessions.find(
                          (sess) =>
                            sess.kind === "desktop" &&
                            (sess.code === d.controlCode ||
                              (!!d.hostKey && !!sess.hostKey && sess.hostKey.toLowerCase() === d.hostKey.toLowerCase())),
                        );
                        return (
                          <li key={d.id} className={`ah-device-card ${d.online ? "" : "offline"} ${liveSession ? "connected" : ""}`}>
                            <div className="ah-device-top">
                              <div className="ah-os-icon">
                                <OsGlyph platform={d.platform} os={d.os} />
                                <span className={`ah-os-dot ${d.online ? "live" : ""}`} />
                              </div>
                              <div className="ah-device-info">
                                <div className="ah-device-name-row">
                                  <span className="ah-device-name" title={d.alias || d.name}>
                                    {d.alias || d.name}
                                  </span>
                                  {self && <span className="custom-pill-tag self">本机</span>}
                                  {liveSession && <span className="custom-pill-tag good">已连接</span>}
                                </div>
                                <span className="ah-device-sub">
                                  {d.online ? (
                                    <button
                                      type="button"
                                      className="ah-code-copy"
                                      title="点击复制 6 位控制码"
                                      onClick={() => {
                                        void navigator.clipboard?.writeText(d.controlCode);
                                        setMsg({ tone: "good", text: `已复制控制码 ${fmtCode(d.controlCode)}` });
                                      }}
                                    >
                                      {fmtCode(d.controlCode)}
                                    </button>
                                  ) : (
                                    "已离线"
                                  )}{" "}
                                  · {d.os || d.platform}
                                </span>
                                {(d.locked || savedVault) && (
                                  <div className="ah-badges">
                                    {d.locked && <span className="custom-pill-tag warn">🔒 已锁屏</span>}
                                    {savedVault && (
                                      <button
                                        type="button"
                                        className="custom-pill-tag good clickable"
                                        title="点击管理该设备的自动解锁状态或清除已存密码"
                                        onClick={() => setVaultManageTarget(d)}
                                      >
                                        ⚡ {savedVault.autoUnlock ? "自动解锁" : "已记住密码"}
                                      </button>
                                    )}
                                  </div>
                                )}
                              </div>
                              <button
                                type="button"
                                className="ah-card-more"
                                title="修改备注、分组或移除设备"
                                aria-label={`管理 ${d.alias || d.name}`}
                                onClick={() => openEditModal(d)}
                              >
                                ⋯
                              </button>
                            </div>
                            <div className="ah-device-foot">
                              {liveSession ? (
                                <button
                                  type="button"
                                  className="ah-connect-btn live"
                                  onClick={() => store.setView(liveSession.id)}
                                >
                                  切到会话
                                </button>
                              ) : d.online ? (
                                <button
                                  type="button"
                                  className={self ? "ah-mini-btn" : "ah-connect-btn"}
                                  disabled={draftBusy}
                                  onClick={() =>
                                    connectDevice(d.controlCode, d.hostKey, d.relayServer, false, {
                                      name: d.alias || d.name,
                                      sameAccount: true,
                                    })
                                  }
                                >
                                  {connectingThis ? "连接中…" : self ? "远程本机" : "远程桌面"}
                                </button>
                              ) : d.macAddrs.length > 0 ? (
                                <button
                                  type="button"
                                  className="ah-mini-btn"
                                  disabled={busy}
                                  onClick={() => void handleWake(d)}
                                >
                                  远程唤醒
                                </button>
                              ) : (
                                <span className="ah-device-sub">离线</span>
                              )}
                              <div className="ah-icon-actions">
                                {d.online && !self && (
                                  <>
                                    <button
                                      type="button"
                                      className="ah-mini-btn"
                                      disabled={draftBusy}
                                      title="仅观看模式（防误触键鼠）"
                                      onClick={() =>
                                        connectDevice(d.controlCode, d.hostKey, d.relayServer, false, {
                                          name: d.alias || d.name,
                                          sameAccount: true,
                                          viewOnly: true,
                                        })
                                      }
                                    >
                                      仅观看
                                    </button>
                                    <button
                                      type="button"
                                      className="ah-mini-btn"
                                      disabled={draftBusy}
                                      title="纯文件传输（不拉取视频流）"
                                      onClick={() =>
                                        connectDevice(d.controlCode, d.hostKey, d.relayServer, true, {
                                          name: d.alias || d.name,
                                          sameAccount: true,
                                        })
                                      }
                                    >
                                      文件
                                    </button>
                                    <button
                                      type="button"
                                      className="ah-mini-btn"
                                      disabled={draftBusy}
                                      title="打开远程终端"
                                      onClick={() =>
                                        connectTerminalDevice(d.controlCode, d.hostKey, d.relayServer, {
                                          name: d.alias || d.name,
                                          sameAccount: true,
                                        })
                                      }
                                    >
                                      终端
                                    </button>
                                    <button
                                      type="button"
                                      className="ah-mini-btn danger"
                                      title="断开当前连入该设备的会话"
                                      onClick={() => void handleKick(d)}
                                    >
                                      断开
                                    </button>
                                  </>
                                )}
                                {!d.online && !self && (
                                  <button
                                    type="button"
                                    className="ah-mini-btn danger"
                                    disabled={busy}
                                    title="从云设备列表移除此离线设备"
                                    onClick={() => void handleDeleteDevice(d)}
                                  >
                                    移除
                                  </button>
                                )}
                              </div>
                            </div>
                          </li>
                        );
                      })}
                    </ul>
                  </div>
                ))}
              </div>
            )}

            {localDevicesCount > 0 && (
              <div className="ah-recent-collapse">
                <button
                  type="button"
                  className="ah-recent-toggle"
                  onClick={() => setRecentOpen((v) => !v)}
                  aria-expanded={recentOpen}
                >
                  <span>{recentOpen ? "▾" : "▸"} 最近直连记录（本地 {localDevicesCount} 台）</span>
                </button>
                {recentOpen && <div className="ah-embedded-card">{recentNode}</div>}
              </div>
            )}
          </div>
        )}

        {nav === "code" && (
          <div className="ah-pane">
            <header className="ah-pane-head">
              <div>
                <h1 className="ah-pane-title">远程协助</h1>
                <p className="ah-pane-desc">
                  远控其他账号或临时伙伴的电脑（同账号设备请在「我的设备」中直接点击连接，无需协助码）
                </p>
              </div>
            </header>

            <div className="ah-embedded-card">{connectNode}</div>

            {showHost && host?.runtime === "running" && host.code && (
              <div className="custom-well">
                <div className="custom-group-title" style={{ marginBottom: 4 }}>
                  <span>让他人协助本机</span>
                </div>
                <div className="custom-form-row" style={{ justifyContent: "space-between", flexWrap: "wrap", gap: 10 }}>
                  <div style={{ display: "flex", gap: 18, alignItems: "center", flexWrap: "wrap" }}>
                    <div>
                      <div className="field-hint" style={{ margin: 0 }}>本机控制码</div>
                      <strong style={{ fontSize: "1.12rem", letterSpacing: "0.06em" }}>{fmtCode(host.code)}</strong>
                    </div>
                    {host.pairing && (
                      <div>
                        <div className="field-hint" style={{ margin: 0 }}>本机协助码</div>
                        <strong style={{ fontSize: "1.12rem", letterSpacing: "0.06em" }}>
                          {showHostAssistCode ? host.pairing : "••••••"}
                        </strong>
                      </div>
                    )}
                  </div>
                  <div className="custom-form-row">
                    {host.pairing && (
                      <>
                        <button
                          type="button"
                          className="ghost-btn small"
                          onClick={() => setShowHostAssistCode((v) => !v)}
                        >
                          {showHostAssistCode ? "隐藏" : "显示"}
                        </button>
                        <button
                          type="button"
                          className="ghost-btn small"
                          onClick={() => {
                            const text = `控制码：${host.code}\n协助码：${host.pairing}`;
                            void navigator.clipboard.writeText(text).then(
                              () => setMsg({ tone: "good", text: "已复制本机控制码与协助码" }),
                              () => setMsg({ tone: "bad", text: "复制失败" }),
                            );
                          }}
                        >
                          复制控制码+协助码
                        </button>
                        <button
                          type="button"
                          className="ghost-btn small"
                          onClick={() => hostAction({ cmd: "newPairing" })}
                        >
                          刷新协助码
                        </button>
                      </>
                    )}
                  </div>
                </div>
              </div>
            )}

            <div className="custom-well">
              <div className="custom-group-title" style={{ marginBottom: 0 }}>
                <span>一次性访客协助码（15 分钟自动失效）</span>
              </div>
              {status?.signedIn && (
                <div className="custom-form-row">
                  <button
                    type="button"
                    className="primary-btn small"
                    disabled={busy}
                    onClick={() => void handleCreateGuest()}
                  >
                    生成本机协助码（15 分钟）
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

            {localDevicesCount > 0 && <div className="ah-embedded-card">{recentNode}</div>}
          </div>
        )}

        {nav === "lan" && (
          <div className="ah-pane">
            <header className="ah-pane-head">
              <div>
                <h1 className="ah-pane-title">局域网发现</h1>
                <p className="ah-pane-desc">自动发现同网段 Airhand 设备（UDP 4435），也支持 Tailscale IP 直连探测</p>
              </div>
              <button type="button" className="ghost-btn small" onClick={() => void refreshAll()}>
                重新扫描
              </button>
            </header>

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
              <div className="custom-well" style={{ textAlign: "center", padding: "28px 20px" }}>
                <p className="field-hint" style={{ margin: 0 }}>
                  正在监听同网段 UDP 4435 广播；同一局域网内运行 Airhand 的设备会自动出现在此处。
                </p>
              </div>
            ) : (
              <ul className="ah-device-grid" role="list">
                {lanPeers.map((p) => {
                  const isSame = Boolean(status?.signedIn && cloudHostKeys.has(p.hostKey.toLowerCase()));
                  return (
                    <li key={p.hostKey} className="ah-device-card">
                      <div className="ah-device-top">
                        <div className="ah-os-icon">
                          <OsGlyph platform={p.platform} os={p.os} />
                          <span className="ah-os-dot live" />
                        </div>
                        <div className="ah-device-info">
                          <div className="ah-device-name-row">
                            <span className="ah-device-name">{p.name}</span>
                            {isSame && <span className="custom-pill-tag good">同账号 · 免密</span>}
                          </div>
                          <span className="ah-device-sub">
                            {fmtCode(p.controlCode)} · {p.sourceIp}
                          </span>
                          {p.locked && (
                            <div className="ah-badges">
                              <span className="custom-pill-tag warn">🔒 已锁屏</span>
                            </div>
                          )}
                        </div>
                      </div>
                      <div className="ah-device-foot">
                        <button
                          type="button"
                          className="ah-connect-btn"
                          disabled={draftBusy}
                          onClick={() =>
                            connectDevice(p.controlCode, p.hostKey, p.relayServer, false, {
                              name: p.name,
                              sameAccount: isSame,
                            })
                          }
                        >
                          直连桌面
                        </button>
                        <div className="ah-icon-actions">
                          <button
                            type="button"
                            className="ah-mini-btn"
                            disabled={draftBusy}
                            onClick={() =>
                              connectDevice(p.controlCode, p.hostKey, p.relayServer, true, {
                                name: p.name,
                                sameAccount: isSame,
                              })
                            }
                          >
                            文件
                          </button>
                          <button
                            type="button"
                            className="ah-mini-btn"
                            disabled={draftBusy}
                            onClick={() =>
                              connectTerminalDevice(p.controlCode, p.hostKey, p.relayServer, {
                                name: p.name,
                                sameAccount: isSame,
                              })
                            }
                          >
                            终端
                          </button>
                        </div>
                      </div>
                    </li>
                  );
                })}
              </ul>
            )}
          </div>
        )}

        {nav === "host" && showHost && (
          <div className="ah-pane">
            <header className="ah-pane-head">
              <div>
                <h1 className="ah-pane-title">本机与安全</h1>
                <p className="ah-pane-desc">查看同账号直连状态、当前控制者、被控安全项及系统权限</p>
              </div>
              <button
                type="button"
                className="ghost-btn small"
                onClick={() => store.openSettings("host")}
              >
                全部本机设置 →
              </button>
            </header>

            <div className="custom-well" style={{ display: "grid", gap: 10 }}>
              <div className="custom-form-row" style={{ justifyContent: "space-between", flexWrap: "wrap" }}>
                <div>
                  <div style={{ fontWeight: 600 }}>同账号设备免协助码直连</div>
                  <div className="field-hint" style={{ margin: 0 }}>
                    {status?.signedIn
                      ? `已自动生效 · 当前账号已同步 ${status.trustedControllerCount ?? 0} 台可信设备（退出登录或移除设备将立即失效）`
                      : "登录账号后，名下所有 Mac / Windows / iOS 设备自动互信，点击即连无需协助码"}
                  </div>
                </div>
                <span className={`status-pill ${status?.signedIn ? "good" : "muted"}`}>
                  <span className="dot" />
                  {status?.signedIn ? "已生效" : "未登录"}
                </span>
              </div>

              {host?.runtime === "running" && (
                <div className="custom-form-row" style={{ flexWrap: "wrap", gap: 8, paddingTop: 4 }}>
                  {host.viewOnly != null && (
                    <button
                      type="button"
                      className="ghost-btn small"
                      onClick={() => hostAction({ cmd: "setViewOnly", on: !host.viewOnly })}
                    >
                      {host.viewOnly ? "当前：仅允许观看（点此允许操作）" : "当前：允许键鼠控制（点此切换仅观看）"}
                    </button>
                  )}
                  {host.exclusiveControl != null && (
                    <button
                      type="button"
                      className="ghost-btn small"
                      disabled={!!host.viewOnly}
                      onClick={() => hostAction({ cmd: "setExclusiveControl", on: !host.exclusiveControl })}
                    >
                      单控独占：{host.exclusiveControl ? "开（接管提示）" : "关（允许协同）"}
                    </button>
                  )}
                  {host.lockOnEnd != null && (
                    <button
                      type="button"
                      className="ghost-btn small"
                      onClick={() => hostAction({ cmd: "setLockOnEnd", on: !host.lockOnEnd })}
                    >
                      结束远程后自动锁屏：{host.lockOnEnd ? "开" : "关"}
                    </button>
                  )}
                  {host.remoteTerminal != null && (
                    <button
                      type="button"
                      className="ghost-btn small"
                      onClick={() => hostAction({ cmd: "setRemoteTerminal", on: !host.remoteTerminal })}
                    >
                      允许远程终端：{host.remoteTerminal ? "开" : "关"}
                    </button>
                  )}
                  {(host.paired ?? 0) > 0 && (
                    <button
                      type="button"
                      className="ghost-btn small"
                      onClick={() => {
                        if (window.confirm(`确认清空本机已授权的 ${host.paired} 台外部设备吗？清空后这些设备再次连接将需要重新输入协助码。`)) {
                          hostAction({ cmd: "forgetPaired" });
                        }
                      }}
                    >
                      清空已授权外部设备（{host.paired}）
                    </button>
                  )}
                </div>
              )}
            </div>

            <div className="ah-embedded-card">{thisDeviceNode}</div>
          </div>
        )}
      </section>

      {vaultManageTarget && manageVault && (
        <div className="custom-modal-backdrop" onClick={() => setVaultManageTarget(null)}>
          <div className="custom-modal" onClick={(e) => e.stopPropagation()}>
            <h3>自动解锁设置 · {vaultManageTarget.alias || vaultManageTarget.name}</h3>
            <p className="field-hint" style={{ margin: 0 }}>
              解锁密码在连上锁屏电脑时自动录入并加密保存在本机（绝不上传服务器）；如电脑修改了密码，下次解锁失败时会提示输入新密码并自动更新。
            </p>
            <div style={{ display: "grid", gap: 10 }}>
              <label className="custom-form-row" style={{ fontSize: "0.9rem" }}>
                <input
                  type="checkbox"
                  disabled={busy}
                  checked={manageVault.autoUnlock}
                  onChange={(e) =>
                    void handleVaultToggle(
                      vaultManageTarget,
                      e.currentTarget.checked,
                      manageVault.requireBiometric,
                    )
                  }
                />
                <span>连上检测到锁屏时静默自动解锁</span>
              </label>
              <label className="custom-form-row" style={{ fontSize: "0.86rem", color: "var(--text-2)" }}>
                <input
                  type="checkbox"
                  disabled={busy}
                  checked={manageVault.requireBiometric}
                  onChange={(e) =>
                    void handleVaultToggle(
                      vaultManageTarget,
                      manageVault.autoUnlock,
                      e.currentTarget.checked,
                    )
                  }
                />
                <span>双重验证：自动解锁前要求本机 Touch ID / 机主确认</span>
              </label>
            </div>
            <div className="custom-form-row" style={{ justifyContent: "space-between", marginTop: 4 }}>
              <button
                type="button"
                className="danger-ghost small"
                disabled={busy}
                onClick={() => void handleVaultDelete(vaultManageTarget)}
              >
                清除已存密码
              </button>
              <button
                type="button"
                className="primary-btn small"
                onClick={() => setVaultManageTarget(null)}
              >
                完成
              </button>
            </div>
          </div>
        </div>
      )}

      {editTarget && (
        <div className="custom-modal-backdrop" onClick={() => setEditTarget(null)}>
          <form
            className="custom-modal"
            onClick={(e) => e.stopPropagation()}
            onSubmit={(e) => void handleSaveDeviceMeta(e)}
          >
            <h3>管理设备 · {editTarget.name}</h3>
            <label className="field">
              <span className="field-label">自定义备注名（留空恢复系统主机名）</span>
              <input
                className="custom-input"
                type="text"
                autoFocus
                maxLength={60}
                value={editAlias}
                onChange={(e) => setEditAlias(e.currentTarget.value)}
                placeholder={editTarget.name}
              />
            </label>
            <label className="field">
              <span className="field-label">分组名称（如 公司 / 家里）</span>
              <input
                className="custom-input"
                type="text"
                maxLength={40}
                value={editGroup}
                onChange={(e) => setEditGroup(e.currentTarget.value)}
                placeholder="默认：我的云设备"
              />
            </label>
            {!isSelfDevice(editTarget) && <SessionOverrideFields
              value={editSession ?? savedOverrides(editTarget.hostKey, null)} onChange={setEditSession} />}
            <div className="custom-form-row" style={{ justifyContent: "space-between", marginTop: 4 }}>
              {!isSelfDevice(editTarget) ? (
                <button
                  type="button"
                  className="danger-ghost small"
                  disabled={busy}
                  onClick={() => void handleDeleteDevice(editTarget)}
                >
                  从云端移除
                </button>
              ) : (
                <span className="field-hint">当前本机</span>
              )}
              <div className="custom-form-row">
                <button type="button" className="ghost-btn small" onClick={() => setEditTarget(null)}>
                  取消
                </button>
                <button type="submit" className="primary-btn small" disabled={busy}>
                  保存
                </button>
              </div>
            </div>
          </form>
        </div>
      )}
      {assistPrompt && (
        <div className="custom-modal-backdrop" onClick={() => setAssistPrompt(null)}>
          <form
            className="custom-modal"
            onClick={(e) => e.stopPropagation()}
            onSubmit={handleSubmitAssistCode}
          >
            <h3>输入协助码 · {assistPrompt.name}</h3>
            <p className="field-hint" style={{ margin: 0 }}>
              {assistPrompt.reason}
            </p>
            <label className="field">
              <span className="field-label">对方的 6 位协助码</span>
              <input
                className="custom-input"
                type="text"
                inputMode="numeric"
                maxLength={6}
                required
                autoFocus
                value={assistCodeInput}
                onChange={(e) => setAssistCodeInput(e.currentTarget.value.replace(/\D/g, "").slice(0, 6))}
                placeholder="请输入 6 位数字协助码"
                autoComplete="off"
              />
            </label>
            <div className="custom-form-row" style={{ justifyContent: "flex-end", marginTop: 4 }}>
              <button type="button" className="ghost-btn small" onClick={() => setAssistPrompt(null)}>
                取消
              </button>
              <button type="submit" className="primary-btn small" disabled={assistCodeInput.length !== 6}>
                立即连接
              </button>
            </div>
          </form>
        </div>
      )}
      {pwdModalOpen && (
        <div className="custom-modal-backdrop" onClick={() => setPwdModalOpen(false)}>
          <form
            className="custom-modal"
            onClick={(e) => e.stopPropagation()}
            onSubmit={(e) => void handleChangeAccountPassword(e)}
          >
            <h3>修改账号登录密码</h3>
            <p className="field-hint" style={{ margin: 0 }}>
              仅修改云账号（{status?.username}）的登录密码，不影响任何电脑的系统锁屏密码。
            </p>
            <label className="field">
              <span className="field-label">当前密码</span>
              <input
                className="custom-input"
                type="password"
                required
                autoFocus
                value={curAccountPwd}
                onChange={(e) => setCurAccountPwd(e.currentTarget.value)}
                autoComplete="current-password"
              />
            </label>
            <label className="field">
              <span className="field-label">新密码（至少 6 位）</span>
              <input
                className="custom-input"
                type="password"
                required
                minLength={6}
                value={newAccountPwd}
                onChange={(e) => setNewAccountPwd(e.currentTarget.value)}
                autoComplete="new-password"
              />
            </label>
            <label className="field">
              <span className="field-label">确认新密码</span>
              <input
                className="custom-input"
                type="password"
                required
                minLength={6}
                value={confirmAccountPwd}
                onChange={(e) => setConfirmAccountPwd(e.currentTarget.value)}
                autoComplete="new-password"
              />
            </label>
            {pwdErr && (
              <div className="alert bad" role="alert">
                <span className="alert-text">{pwdErr}</span>
              </div>
            )}
            <div className="custom-form-row" style={{ justifyContent: "flex-end", marginTop: 4 }}>
              <button type="button" className="ghost-btn small" onClick={() => setPwdModalOpen(false)}>
                取消
              </button>
              <button type="submit" className="primary-btn small" disabled={busy}>
                {busy ? "提交中…" : "确认修改"}
              </button>
            </div>
          </form>
        </div>
      )}
    </div>
  );
}
