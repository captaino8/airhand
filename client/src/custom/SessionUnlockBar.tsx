// Frosted-glass lock-screen unlock overlay:
// * Password entry & remember happens right on the lock screen (not pre-configured on Home cards).
// * Saves or updates the local AES-256-GCM vault ONLY after the remote host confirms unlock succeeded.
// * When a saved password becomes outdated (auto-unlock fails), prompts to update OS password and
//   automatically overwrites the saved password once the new password unlocks the screen.
import { useCallback, useEffect, useRef, useState } from "react";
import type { RemoteSession } from "../lib/session";
import { store } from "../lib/store";
import { isDesktopCustomAvailable, phase2Api, type UnlockResult, type VaultEntryMeta } from "./phase2-api";

export const UNLOCK_MANAGE_EVENT = "airhand:unlock-manage";

function passwordPhrase(s: RemoteSession): string {
  const os = `${s.hostPlatform ?? ""} ${s.hostOs ?? ""}`.toLowerCase();
  if (os.includes("mac") || os.includes("darwin")) return "macOS 登录密码";
  if (os.includes("win")) return "Windows 开机密码";
  return "系统登录密码";
}

function errorMessageFor(res: UnlockResult, phrase: string, wasAutoOutdated: boolean): string {
  switch (res) {
    case "failed":
      return wasAutoOutdated
        ? `已保存的密码无法解锁，如电脑已修改密码请重新输入 ${phrase}（解锁成功后自动更新）`
        : `解锁未生效：请确认 ${phrase} 正确；若被控端为 macOS，请确认已在被控端「设置 → 本机」启用「锁屏自动解锁服务」`;
    case "circuitOpen":
      return "连续解锁失败，已触发 5 分钟防锁号保护";
    case "daemonRequired":
      return "请在被控端「设置 → 本机」点击「一键启用锁屏解锁服务」后重试";
    case "unsupported":
      return "当前被控端暂不支持远程自动解锁";
    case "unlocked":
      return "远端屏幕已解锁";
    case "notLocked":
      return "远端屏幕当前未锁定";
  }
}

interface PendingSave {
  hostKey: string;
  password: string;
  remember: boolean;
  isUpdate: boolean;
}

export function SessionUnlockBar({ s }: { s: RemoteSession }) {
  const lockState = s.lockState;
  const [vault, setVault] = useState<VaultEntryMeta | null>(null);
  const [showManual, setShowManual] = useState(false);
  const [manageOpen, setManageOpen] = useState(false);
  const [forceUnlockForm, setForceUnlockForm] = useState(false);
  const [outdatedPrompt, setOutdatedPrompt] = useState(false);
  const [showPass, setShowPass] = useState(false);
  const [minimized, setMinimized] = useState(false);
  const [manualPass, setManualPass] = useState("");
  const [remember, setRemember] = useState(true);
  const [busy, setBusy] = useState(false);
  const [localError, setLocalError] = useState<string | null>(null);
  const [statusToast, setStatusToast] = useState<string | null>(null);
  const [shakeTick, setShakeTick] = useState(0);

  const autoTriedRef = useRef(false);
  const lastAttemptSourceRef = useRef<"auto" | "manual" | null>(null);
  const pendingSaveRef = useRef<PendingSave | null>(null);

  const phrase = passwordPhrase(s);
  const hostKey =
    s.hostKey ??
    store
      .get()
      .devices.find((d) => d.server === s.server && d.code === s.code)
      ?.hostKey ??
    null;

  const refreshVault = useCallback(async () => {
    if (!isDesktopCustomAvailable() || !hostKey) {
      setVault(null);
      return;
    }
    try {
      const list = await phase2Api.vaultList();
      setVault(list.find((e) => e.hostKey === hostKey) ?? null);
    } catch {
      setVault(null);
    }
  }, [hostKey]);

  useEffect(() => {
    void refreshVault();
  }, [refreshVault, lockState?.locked, manageOpen]);

  // Clear any in-flight plaintext password on unmount.
  useEffect(() => {
    return () => {
      pendingSaveRef.current = null;
    };
  }, []);

  // Listen for toolbar "自动解锁与安全" open requests.
  useEffect(() => {
    const onOpen = (ev: Event) => {
      const detail = (ev as CustomEvent<{ sid?: string }>).detail;
      if (detail?.sid && detail.sid !== s.id) return;
      if (s.lockState?.locked) {
        setMinimized(false);
      } else {
        setManageOpen(true);
        setForceUnlockForm(false);
      }
    };
    window.addEventListener(UNLOCK_MANAGE_EVENT, onOpen);
    return () => window.removeEventListener(UNLOCK_MANAGE_EVENT, onOpen);
  }, [s]);

  // Auto-dismiss green status toast cleanly.
  useEffect(() => {
    if (!statusToast) return;
    const t = window.setTimeout(() => setStatusToast(null), 2600);
    return () => window.clearTimeout(t);
  }, [statusToast]);

  // Handle transition to UNLOCKED: commit pending password save/update ONLY now!
  useEffect(() => {
    if (!lockState?.locked) {
      autoTriedRef.current = false;
      setBusy(false);
      setMinimized(false);
      setShowManual(false);
      setOutdatedPrompt(false);
      setShowPass(false);
      setForceUnlockForm(false);

      const pending = pendingSaveRef.current;
      if (pending) {
        pendingSaveRef.current = null;
        if (
          pending.remember &&
          isDesktopCustomAvailable() &&
          (lockState?.result === "unlocked" || lockState?.result === undefined)
        ) {
          const requireBio = vault?.requireBiometric ?? false;
          void phase2Api
            .vaultSave(pending.hostKey, pending.password, true, requireBio)
            .then((saved) => {
              setVault(saved);
              setStatusToast(
                pending.isUpdate
                  ? "远端屏幕已解锁，已自动更新记住的密码"
                  : "远端屏幕已解锁，已记住密码（下次自动解锁）",
              );
            })
            .catch(() => {
              setStatusToast("远端屏幕已解锁");
            });
        } else if (lockState?.result === "unlocked") {
          setStatusToast("远端屏幕已解锁");
        }
      } else if (lockState?.result === "unlocked") {
        setStatusToast("远端屏幕已解锁");
      }

      if (lockState?.result === "unlocked" || lockState?.result === "notLocked") {
        const t = window.setTimeout(() => s.clearLockResult(), 1800);
        return () => window.clearTimeout(t);
      }
    }
  }, [lockState?.locked, lockState?.result, s, vault?.requireBiometric]);

  // Handle unlock FAILURE: discard pending save (never save wrong password!) and prompt update.
  useEffect(() => {
    if (lockState?.locked && lockState.result && lockState.result !== "unlocked") {
      pendingSaveRef.current = null;
      setBusy(false);
      setShowManual(true);
      setShakeTick((n) => n + 1);
      if (lockState.result === "failed" && lastAttemptSourceRef.current === "auto" && vault) {
        setOutdatedPrompt(true);
        setRemember(true);
      }
    }
  }, [lockState?.locked, lockState?.result, vault]);

  // Zero-popup automatic unlock once per lock cycle when enabled and hostKey matches.
  useEffect(() => {
    if (
      !isDesktopCustomAvailable() ||
      !lockState?.locked ||
      !lockState.canUnlock ||
      !hostKey ||
      !vault?.autoUnlock ||
      autoTriedRef.current
    ) {
      return;
    }
    autoTriedRef.current = true;
    lastAttemptSourceRef.current = "auto";
    setBusy(true);
    setLocalError(null);
    void phase2Api
      .vaultReadForUnlock(hostKey, `自动解锁远程电脑 ${s.hostName || s.code}`)
      .then((pw) => {
        s.sendUnlock(pw);
      })
      .catch((err) => {
        setLocalError(String(err));
        setBusy(false);
        setShowManual(true);
      });
  }, [lockState?.locked, lockState?.canUnlock, hostKey, vault?.autoUnlock, s]);

  // Watchdog: never leave the unlock card stuck spinning if host drops reply or is an older build.
  useEffect(() => {
    if (!busy) return;
    const id = window.setTimeout(() => {
      pendingSaveRef.current = null;
      setBusy(false);
      setShowManual(true);
      setLocalError("解锁请求超时，请检查远端锁屏状态或手动重试");
    }, 12_000);
    return () => window.clearTimeout(id);
  }, [busy]);

  // Allow Escape to close management modal or minimize lock overlay cleanly.
  useEffect(() => {
    if (!manageOpen && !lockState?.locked) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      e.stopPropagation();
      if (manageOpen) {
        setManageOpen(false);
        setForceUnlockForm(false);
      } else if (lockState?.locked && !minimized) {
        setMinimized(true);
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [manageOpen, lockState?.locked, minimized]);

  const unlockWithSaved = async () => {
    if (!hostKey || busy) return;
    setBusy(true);
    setLocalError(null);
    lastAttemptSourceRef.current = "auto";
    try {
      const pw = await phase2Api.vaultReadForUnlock(hostKey, `解锁远程电脑 ${s.hostName || s.code}`);
      s.sendUnlock(pw);
    } catch (err) {
      setLocalError(String(err));
      setBusy(false);
      setShowManual(true);
    }
  };

  const submitManual = (e: React.FormEvent) => {
    e.preventDefault();
    if (!manualPass || busy) return;
    setBusy(true);
    setLocalError(null);
    const pw = manualPass;
    setManualPass("");
    lastAttemptSourceRef.current = "manual";
    if (remember && hostKey && isDesktopCustomAvailable()) {
      pendingSaveRef.current = {
        hostKey,
        password: pw,
        remember: true,
        isUpdate: !!vault,
      };
    } else {
      pendingSaveRef.current = null;
    }
    s.sendUnlock(pw);
    if (manageOpen) {
      setManageOpen(false);
      setForceUnlockForm(false);
    }
  };

  const handleDeleteVault = async () => {
    if (!hostKey) return;
    setBusy(true);
    try {
      await phase2Api.vaultDelete(hostKey);
      setVault(null);
      setOutdatedPrompt(false);
      setShowManual(true);
      setStatusToast("已清除该设备记住的解锁密码");
    } catch (err) {
      setLocalError(String(err));
    } finally {
      setBusy(false);
    }
  };

  const handleToggleFlags = async (autoUnlock: boolean, requireBiometric: boolean) => {
    if (!hostKey) return;
    setBusy(true);
    try {
      const next = await phase2Api.vaultUpdateFlags(hostKey, autoUnlock, requireBiometric);
      setVault(next);
    } catch (err) {
      setLocalError(String(err));
    } finally {
      setBusy(false);
    }
  };

  // Unlocked state: show green toast (if any) or on-demand management card opened from toolbar.
  if (!lockState?.locked) {
    return (
      <>
        {statusToast && (
          <div
            role="status"
            className="custom-stage-pill custom-unlock-mini ok"
            onClick={() => {
              setStatusToast(null);
              s.clearLockResult();
            }}
          >
            <span>✓ {statusToast}</span>
          </div>
        )}
        {manageOpen && (
          <div className="custom-unlock-backdrop" onClick={() => setManageOpen(false)}>
            <div
              role="dialog"
              aria-label="自动解锁与密码管理"
              className="custom-unlock-card"
              onClick={(e) => e.stopPropagation()}
            >
              <button
                type="button"
                className="custom-unlock-close"
                title="关闭"
                onClick={() => setManageOpen(false)}
              >
                ✕
              </button>
              <div className="custom-unlock-avatar" aria-hidden="true">
                <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
                  <rect x="4" y="11" width="16" height="10" rx="2.5" />
                  <path d="M8 11V7a4 4 0 0 1 8 0v4" />
                </svg>
              </div>
              <div className="custom-unlock-host">自动解锁 · {s.hostName || s.code}</div>

              {forceUnlockForm ? (
                <>
                  <div className="custom-unlock-sub">输入 {phrase} 立即尝试解锁</div>
                  <form onSubmit={submitManual} style={{ width: "100%", display: "grid", gap: 10 }}>
                    <div className="custom-unlock-input-wrap">
                      <input
                        type={showPass ? "text" : "password"}
                        autoFocus
                        disabled={busy}
                        value={manualPass}
                        onChange={(e) => setManualPass(e.currentTarget.value)}
                        placeholder={`输入 ${phrase}`}
                      />
                      <button
                        type="submit"
                        className="custom-unlock-go"
                        disabled={busy || !manualPass}
                        title="发送解锁"
                      >
                        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round">
                          <path d="M5 12h14" />
                          <path d="m13 6 6 6-6 6" />
                        </svg>
                      </button>
                    </div>
                    {hostKey && isDesktopCustomAvailable() && (
                      <label className="custom-unlock-check" style={{ justifyContent: "center" }}>
                        <input
                          type="checkbox"
                          checked={remember}
                          onChange={(e) => setRemember(e.currentTarget.checked)}
                        />
                        <span>
                          {vault
                            ? "解锁成功后更新已保存的密码"
                            : "记住密码，下次连上自动解锁"}
                        </span>
                      </label>
                    )}
                    <button
                      type="button"
                      className="custom-unlock-link"
                      onClick={() => setForceUnlockForm(false)}
                    >
                      返回
                    </button>
                  </form>
                </>
              ) : vault ? (
                <>
                  <div className="custom-unlock-sub">
                    已在本机加密记住 {phrase}，仅本地存储、绝不上传服务器
                  </div>
                  <div style={{ width: "100%", display: "grid", gap: 10, textAlign: "left" }}>
                    <label className="custom-unlock-check">
                      <input
                        type="checkbox"
                        disabled={busy}
                        checked={vault.autoUnlock}
                        onChange={(e) => void handleToggleFlags(e.currentTarget.checked, vault.requireBiometric)}
                      />
                      <span>连上检测到锁屏时静默自动解锁</span>
                    </label>
                    <label className="custom-unlock-check">
                      <input
                        type="checkbox"
                        disabled={busy}
                        checked={vault.requireBiometric}
                        onChange={(e) => void handleToggleFlags(vault.autoUnlock, e.currentTarget.checked)}
                      />
                      <span>
                        双重验证：自动解锁前要求本机{" "}
                        {navigator.platform.toLowerCase().includes("mac") ? "Touch ID" : "Windows Hello"} 确认
                      </span>
                    </label>
                  </div>
                  <div className="custom-unlock-actions-row">
                    <button
                      type="button"
                      className="custom-unlock-link"
                      onClick={() => setForceUnlockForm(true)}
                    >
                      手动输入解锁
                    </button>
                    <button
                      type="button"
                      className="custom-unlock-link danger"
                      disabled={busy}
                      onClick={() => void handleDeleteVault()}
                    >
                      清除已存密码
                    </button>
                  </div>
                </>
              ) : (
                <>
                  <div className="custom-unlock-sub">
                    当前屏幕未锁定；下次连上处于锁屏状态的该电脑时，可直接输入 {phrase} 并勾选自动解锁。
                  </div>
                  <button
                    type="button"
                    className="custom-unlock-link"
                    onClick={() => setForceUnlockForm(true)}
                  >
                    屏幕其实已锁屏？手动输入密码解锁
                  </button>
                </>
              )}
              {localError && <div className="custom-unlock-err">{localError}</div>}
            </div>
          </div>
        )}
      </>
    );
  }

  if (minimized) {
    return (
      <button
        type="button"
        className="custom-stage-pill custom-unlock-mini"
        onClick={() => setMinimized(false)}
      >
        <span>🔒 被控端已锁屏 · 点击快捷解锁</span>
      </button>
    );
  }

  const errText =
    localError ||
    (lockState.result && lockState.result !== "unlocked"
      ? errorMessageFor(lockState.result, phrase, outdatedPrompt)
      : null);
  const useSavedView = !!vault && !showManual && !outdatedPrompt;

  return (
    <div className="custom-unlock-backdrop" onClick={() => setMinimized(true)}>
      <div
        key={shakeTick > 0 ? `shake-${shakeTick}` : "card"}
        role="dialog"
        aria-label="快捷解锁远端屏幕"
        className={`custom-unlock-card ${shakeTick > 0 ? "shake" : ""}`}
        onClick={(e) => e.stopPropagation()}
      >
        <button
          type="button"
          className="custom-unlock-close"
          title="收起面板（可直接操作远端画面）"
          onClick={() => setMinimized(true)}
        >
          ✕
        </button>

        <div className={`custom-unlock-avatar ${busy ? "busy" : ""}`} aria-hidden="true">
          <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
            <rect x="4" y="11" width="16" height="10" rx="2.5" />
            <path d="M8 11V7a4 4 0 0 1 8 0v4" />
          </svg>
        </div>

        <div className="custom-unlock-host">
          {outdatedPrompt ? "无法解锁电脑" : s.hostName || s.code}
        </div>
        <div className="custom-unlock-sub">
          {busy
            ? "正在尝试自动解锁远端屏幕…"
            : outdatedPrompt
              ? `请更新 ${s.hostName || s.code} 的 ${phrase}`
              : `远端已锁屏，输入 ${phrase} 即可快速进入桌面`}
        </div>

        {useSavedView ? (
          <>
            <button
              type="button"
              className="custom-unlock-primary"
              disabled={busy}
              onClick={() => void unlockWithSaved()}
            >
              {busy ? (
                <>
                  <span className="custom-unlock-spinner" />
                  <span>正在解锁…</span>
                </>
              ) : (
                <span>一键解锁</span>
              )}
            </button>
            <div className="custom-unlock-actions-row">
              <button
                type="button"
                className="custom-unlock-link"
                disabled={busy}
                onClick={() => setShowManual(true)}
              >
                输入 / 更新密码
              </button>
              <button
                type="button"
                className="custom-unlock-link danger"
                disabled={busy}
                onClick={() => void handleDeleteVault()}
              >
                清除已存密码
              </button>
            </div>
          </>
        ) : (
          <form onSubmit={submitManual} style={{ width: "100%", display: "grid", gap: 10 }}>
            <div className="custom-unlock-input-wrap">
              <input
                type={showPass ? "text" : "password"}
                autoFocus
                disabled={busy}
                value={manualPass}
                onChange={(e) => setManualPass(e.currentTarget.value)}
                placeholder={outdatedPrompt ? `输入新的 ${phrase}` : `输入 ${phrase}`}
              />
              {manualPass && (
                <button
                  type="button"
                  className="custom-unlock-eye"
                  tabIndex={-1}
                  title={showPass ? "隐藏密码" : "显示密码"}
                  onClick={() => setShowPass((v) => !v)}
                >
                  <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
                    {showPass ? (
                      <>
                        <path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94" />
                        <path d="M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19" />
                        <line x1="1" y1="1" x2="23" y2="23" />
                      </>
                    ) : (
                      <>
                        <path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z" />
                        <circle cx="12" cy="12" r="3" />
                      </>
                    )}
                  </svg>
                </button>
              )}
              <button
                type="submit"
                className="custom-unlock-go"
                disabled={busy || !manualPass}
                title="立即解锁"
              >
                {busy ? (
                  <span className="custom-unlock-spinner" />
                ) : (
                  <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round">
                    <path d="M5 12h14" />
                    <path d="m13 6 6 6-6 6" />
                  </svg>
                )}
              </button>
            </div>
            {hostKey && isDesktopCustomAvailable() && (
              <label className="custom-unlock-check" style={{ justifyContent: "center" }}>
                <input
                  type="checkbox"
                  checked={remember}
                  onChange={(e) => setRemember(e.currentTarget.checked)}
                />
                <span>
                  {vault
                    ? "解锁成功后更新已保存的密码（下次自动解锁）"
                    : "记住密码，下次连上自动解锁"}
                </span>
              </label>
            )}
            {vault && (
              <div className="custom-unlock-actions-row">
                {!outdatedPrompt && (
                  <button
                    type="button"
                    className="custom-unlock-link"
                    onClick={() => setShowManual(false)}
                  >
                    返回一键解锁
                  </button>
                )}
                <button
                  type="button"
                  className="custom-unlock-link danger"
                  disabled={busy}
                  onClick={() => void handleDeleteVault()}
                >
                  清除已存密码
                </button>
              </div>
            )}
          </form>
        )}

        {errText && <div className="custom-unlock-err">{errText}</div>}
        <div className="custom-unlock-foot">密码仅使用本机硬件密钥加密保存，绝不上传服务器</div>
      </div>
    </div>
  );
}
