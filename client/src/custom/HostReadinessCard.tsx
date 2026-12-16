// Isolated Phase 2 Host Settings panel: One-click Unattended Readiness Self-Check & macOS Unlock Daemon control.
import { useCallback, useEffect, useState } from "react";
import { isDesktopCustomAvailable, phase2Api, type ReadinessReport } from "./phase2-api";

const LABELS: Record<string, string> = {
  screenPermission: "屏幕与系统录音权限",
  inputPermission: "辅助功能（键鼠注入）权限",
  autoStart: "开机 / 登录自动启动",
  unlockDaemon: "锁屏解锁守护进程（SMAppService / Session 0）",
  lockOnEnd: "断开远程后自动锁屏",
  autoPrivacy: "连入自动开启防窥幕布",
  accountSync: "账号设备云同步",
  wolReady: "局域网 WoL 网卡 MAC 检测",
};

export function HostReadinessCard() {
  if (!isDesktopCustomAvailable()) return null;
  return <HostReadinessCardInner />;
}

function HostReadinessCardInner() {
  const [report, setReport] = useState<ReadinessReport | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const refresh = useCallback(async () => {
    try {
      setError(null);
      setReport(await phase2Api.readinessCheck());
    } catch (e) {
      setError(String(e));
    }
  }, []);

  useEffect(() => {
    void refresh();
  }, [refresh]);

  const toggleDaemon = async (on: boolean) => {
    setBusy(true);
    setError(null);
    try {
      await phase2Api.setUnlockDaemon(on);
      await refresh();
    } catch (e) {
      setError(String(e));
    } finally {
      setBusy(false);
    }
  };

  if (!report) return null;

  const isMac = report.platform === "mac";
  const daemonOn = report.daemonStatus === "Running" || report.daemonStatus === "InstalledNotRunning";

  return (
    <section className="group">
      <h2 className="group-title">无人值守与锁屏解锁自检</h2>
      <div className="rows">
        {isMac && (
          <div className="row">
            <div className="row-text">
              <div className="row-title">macOS 锁屏解锁后台守护进程</div>
              <div className="row-desc">
                注册本地 root SMAppService 守护进程（经 SecCode 签名校验），打通 macOS 锁屏界面远程解锁（不含冷重启 FileVault）。当前状态：{report.daemonStatus}
              </div>
            </div>
            <div className="row-control" style={{ display: "flex", gap: 8 }}>
              <button
                className={daemonOn ? "ghost-btn small" : "primary-btn small"}
                disabled={busy}
                onClick={() => void toggleDaemon(!daemonOn)}
              >
                {daemonOn ? "停用守护进程" : "注册并启用"}
              </button>
              <button className="ghost-btn small" disabled={busy} onClick={() => void refresh()}>
                重新检测
              </button>
            </div>
          </div>
        )}
        {report.items.map((item) => (
          <div className="row" key={item.id}>
            <div className="row-text">
              <div className="row-title">{LABELS[item.id] ?? item.id}</div>
              <div className="row-desc">{item.detail}</div>
            </div>
            <div className="row-control">
              <span className={`status-pill ${item.ok ? "good" : "warn"}`}>
                <span className="dot" />
                {item.ok ? "就绪" : "待配置"}
              </span>
            </div>
          </div>
        ))}
        {report.lanIps.length > 0 && (
          <div className="row">
            <div className="row-text">
              <div className="row-title">本机局域网 / Tailscale 地址</div>
              <div className="row-desc">{report.lanIps.join(" · ")}</div>
            </div>
          </div>
        )}
        {error && (
          <div className="alert bad" role="alert">
            <span className="alert-text">{error}</span>
          </div>
        )}
      </div>
    </section>
  );
}
