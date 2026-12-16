// UU-Remote–inspired frosted-glass lock-screen unlock overlay & zero-popup auto-unlock.
import { useEffect, useRef, useState } from "react";
import type { RemoteSession } from "../lib/session";
import { store } from "../lib/store";
import { isDesktopCustomAvailable, phase2Api, type UnlockResult, type VaultEntryMeta } from "./phase2-api";

const RESULT_TEXT: Record<UnlockResult, string> = {
  unlocked: "远端屏幕已解锁",
  notLocked: "远端屏幕当前未锁定",
  failed: "解锁未生效：请确认密码正确；若被控端为 macOS，请在被控端「设置 → 本机」一键启用「锁屏自动解锁服务」",
  circuitOpen: "连续解锁失败，已触发 5 分钟防锁号保护",
  daemonRequired: "请在被控端「设置 → 本机」点击「一键启用锁屏解锁服务」后重试",
  unsupported: "当前被控端暂不支持远程自动解锁",
};

export function SessionUnlockBar({ s }: { s: RemoteSession }) {
  const lockState = s.lockState;
  const [vault, setVault] = useState<VaultEntryMeta | null>(null);
  const [showManual, setShowManual] = useState(false);
  const [showPass, setShowPass] = useState(false);
  const [minimized, setMinimized] = useState(false);
  const [manualPass, setManualPass] = useState("");
  const [remember, setRemember] = useState(true);
  const [busy, setBusy] = useState(false);
  const [localError, setLocalError] = useState<string | null>(null);
  const [shakeTick, setShakeTick] = useState(0);
  const autoTriedRef = useRef(false);

  const hostKey =
    store
      .get()
      .devices.find((d) => d.server === s.server && d.code === s.code)
      ?.hostKey ?? null;

  useEffect(() => {
    if (!isDesktopCustomAvailable() || !hostKey) {
      setVault(null);
      return;
    }
    void phase2Api
      .vaultList()
      .then((list) => setVault(list.find((e) => e.hostKey === hostKey) ?? null))
      .catch(() => setVault(null));
  }, [hostKey, lockState?.locked]);

  // Reset per-lock-cycle state once unlocked; auto-dismiss green unlocked toast smoothly.
  useEffect(() => {
    if (!lockState?.locked) {
      autoTriedRef.current = false;
      setBusy(false);
      setMinimized(false);
      setShowManual(false);
      setShowPass(false);
      if (lockState?.result === "unlocked" || lockState?.result === "notLocked") {
        const t = window.setTimeout(() => s.clearLockResult(), 1800);
        return () => window.clearTimeout(t);
      }
    }
  }, [lockState?.locked, lockState?.result, s]);

  // Trigger shake feedback & switch to manual input when an unlock attempt fails.
  useEffect(() => {
    if (lockState?.locked && lockState.result && lockState.result !== "unlocked") {
      setBusy(false);
      setShowManual(true);
      setShakeTick((n) => n + 1);
    }
  }, [lockState?.locked, lockState?.result]);

  // UU-style zero-popup automatic unlock once per lock cycle when enabled and hostKey matches.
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

  const unlockWithSaved = async () => {
    if (!hostKey || busy) return;
    setBusy(true);
    setLocalError(null);
    try {
      const pw = await phase2Api.vaultReadForUnlock(hostKey, `解锁远程电脑 ${s.hostName || s.code}`);
      s.sendUnlock(pw);
    } catch (err) {
      setLocalError(String(err));
      setBusy(false);
      setShowManual(true);
    }
  };

  const submitManual = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!manualPass || busy) return;
    setBusy(true);
    setLocalError(null);
    const pw = manualPass;
    setManualPass("");
    try {
      // Save with requireBiometric = false by default for UU-Remote–like silent auto-unlock.
      if (remember && hostKey && isDesktopCustomAvailable()) {
        const saved = await phase2Api.vaultSave(hostKey, pw, true, false);
        setVault(saved);
      }
      s.sendUnlock(pw);
    } catch (err) {
      setLocalError(String(err));
      setBusy(false);
    }
  };

  if (!lockState) return null;

  if (!lockState.locked) {
    if (!lockState.result && !localError) return null;
    return (
      <div
        role="status"
        className="custom-stage-pill custom-unlock-mini ok"
        onClick={() => s.clearLockResult()}
      >
        <span>✓ {lockState.result ? RESULT_TEXT[lockState.result] : localError}</span>
      </div>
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
    localError || (lockState.result && lockState.result !== "unlocked" ? RESULT_TEXT[lockState.result] : null);
  const useSavedView = !!vault && !showManual;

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

        <div className="custom-unlock-host">{s.hostName || s.code}</div>
        <div className="custom-unlock-sub">
          {busy ? "正在自动解锁远端屏幕…" : "远端已锁屏，输入系统密码即可快速进入桌面"}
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
            <button
              type="button"
              className="custom-unlock-link"
              disabled={busy}
              onClick={() => setShowManual(true)}
            >
              输入其他密码
            </button>
          </>
        ) : (
          <form onSubmit={(e) => void submitManual(e)} style={{ width: "100%", display: "grid", gap: 10 }}>
            <div className="custom-unlock-input-wrap">
              <input
                type={showPass ? "text" : "password"}
                autoFocus
                disabled={busy}
                value={manualPass}
                onChange={(e) => setManualPass(e.currentTarget.value)}
                placeholder="输入被控端锁屏密码"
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
                <span>记住密码，下次连上自动解锁</span>
              </label>
            )}
            {vault && (
              <button
                type="button"
                className="custom-unlock-link"
                onClick={() => setShowManual(false)}
              >
                返回一键解锁
              </button>
            )}
          </form>
        )}

        {errText && <div className="custom-unlock-err">{errText}</div>}
      </div>
    </div>
  );
}
