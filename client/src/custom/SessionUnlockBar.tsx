// Isolated Phase 2 remote session lock-screen banner & zero-knowledge auto-unlock controller.
import { useEffect, useRef, useState } from "react";
import type { RemoteSession } from "../lib/session";
import { store } from "../lib/store";
import { isDesktopCustomAvailable, phase2Api, type UnlockResult, type VaultEntryMeta } from "./phase2-api";

const RESULT_TEXT: Record<UnlockResult, string> = {
  unlocked: "远端屏幕已解锁",
  notLocked: "远端屏幕当前未锁定",
  failed: "解锁失败：密码可能已变更或锁屏框未就绪",
  circuitOpen: "连续解锁失败，已触发 5 分钟防锁号熔断保护",
  daemonRequired: "macOS 被控端需在「设置 → 本机」启用锁屏解锁守护进程后才可远程解锁",
  unsupported: "当前被控端平台暂不支持远程自动解锁",
};

export function SessionUnlockBar({ s }: { s: RemoteSession }) {
  const lockState = s.lockState;
  const [vault, setVault] = useState<VaultEntryMeta | null>(null);
  const [manualOpen, setManualOpen] = useState(false);
  const [manualPass, setManualPass] = useState("");
  const [remember, setRemember] = useState(true);
  const [busy, setBusy] = useState(false);
  const [localError, setLocalError] = useState<string | null>(null);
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

  // Reset one-shot guard once remote unlocks so a subsequent lock cycle can auto-unlock again.
  useEffect(() => {
    if (!lockState?.locked) {
      autoTriedRef.current = false;
    }
  }, [lockState?.locked]);

  // Trigger zero-knowledge auto-unlock once per lock cycle when enabled and hostKey is verified.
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
      })
      .finally(() => {
        setBusy(false);
      });
  }, [lockState?.locked, lockState?.canUnlock, hostKey, vault?.autoUnlock, s]);

  const unlockWithSaved = async () => {
    if (!hostKey) return;
    setBusy(true);
    setLocalError(null);
    try {
      const pw = await phase2Api.vaultReadForUnlock(hostKey, `解锁远程电脑 ${s.hostName || s.code}`);
      s.sendUnlock(pw);
    } catch (err) {
      setLocalError(String(err));
    } finally {
      setBusy(false);
    }
  };

  const submitManual = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!manualPass) return;
    setBusy(true);
    setLocalError(null);
    const pw = manualPass;
    setManualPass("");
    try {
      if (remember && hostKey && isDesktopCustomAvailable()) {
        const saved = await phase2Api.vaultSave(hostKey, pw, true, true);
        setVault(saved);
      }
      s.sendUnlock(pw);
      setManualOpen(false);
    } catch (err) {
      setLocalError(String(err));
    } finally {
      setBusy(false);
    }
  };

  if (!lockState) return null;
  if (!lockState.locked && !lockState.result && !localError) return null;

  return (
    <div
      role="status"
      style={{
        position: "absolute",
        top: 12,
        left: "50%",
        transform: "translateX(-50%)",
        zIndex: 25,
        background: "rgba(18, 22, 30, 0.92)",
        color: "#f8fafc",
        padding: "8px 14px",
        borderRadius: 10,
        boxShadow: "0 6px 24px rgba(0,0,0,0.35)",
        display: "flex",
        flexDirection: "column",
        gap: 8,
        maxWidth: 520,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 10, flexWrap: "wrap" }}>
        <span>
          {lockState.locked
            ? "被控端处于锁屏状态"
            : lockState.result
              ? RESULT_TEXT[lockState.result]
              : ""}
        </span>
        {lockState.locked && vault && (
          <button
            className="primary-btn small"
            disabled={busy}
            onClick={() => void unlockWithSaved()}
          >
            {busy ? "解锁中…" : "用已保存密码解锁"}
          </button>
        )}
        {lockState.locked && (
          <button
            className="ghost-btn small"
            disabled={busy}
            onClick={() => setManualOpen((v) => !v)}
          >
            输入密码解锁
          </button>
        )}
        {!lockState.locked && lockState.result && (
          <button className="text-btn" onClick={() => s.clearLockResult()}>
            关闭
          </button>
        )}
      </div>

      {lockState.locked && lockState.result && (
        <div style={{ fontSize: 12, color: "#fbbf24" }}>{RESULT_TEXT[lockState.result]}</div>
      )}
      {localError && <div style={{ fontSize: 12, color: "#f87171" }}>{localError}</div>}

      {manualOpen && lockState.locked && (
        <form onSubmit={(e) => void submitManual(e)} style={{ display: "flex", gap: 8, flexWrap: "wrap", alignItems: "center" }}>
          <input
            type="password"
            autoFocus
            value={manualPass}
            onChange={(e) => setManualPass(e.currentTarget.value)}
            placeholder="输入被控端锁屏密码"
            style={{ minWidth: 180 }}
          />
          {hostKey && isDesktopCustomAvailable() && (
            <label style={{ display: "flex", alignItems: "center", gap: 4, fontSize: 12 }}>
              <input
                type="checkbox"
                checked={remember}
                onChange={(e) => setRemember(e.currentTarget.checked)}
              />
              <span>记住并自动解锁</span>
            </label>
          )}
          <button type="submit" className="primary-btn small" disabled={busy}>
            立即解锁
          </button>
        </form>
      )}
    </div>
  );
}
