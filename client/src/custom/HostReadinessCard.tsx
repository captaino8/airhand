// Isolated Phase 2 Host Settings panel: One-click Unattended Readiness Self-Check & UU-style macOS Root Unlock Daemon.
import { useCallback, useEffect, useState } from "react";
import { hostAction } from "../lib/actions";
import { isDesktopCustomAvailable, phase2Api, type Chroma444Status, type ReadinessReport } from "./phase2-api";

const LABELS: Record<string, string> = {
  screenPermission: "屏幕与系统录音权限",
  inputPermission: "辅助功能（键鼠操控）权限",
  autoStart: "开机 / 登录自动启动",
  unlockDaemon: "锁屏自动解锁服务（UU 远程同款）",
  lockOnEnd: "断开远程后自动锁屏",
  autoPrivacy: "连入自动开启防窥幕布",
  accountSync: "账号设备云同步",
  wolReady: "局域网 WoL 网卡 MAC 检测",
};

const DETAIL_TEXT: Record<string, string> = {
  granted: "已授权",
  missing: "未授权（控制端将看不到画面或无法操控）",
  enabled: "已开启",
  disabled: "未开启",
  automatic: "连入自动开启",
  manual: "手动开关",
  signedOut: "未登录云账号",
  noMac: "未检测到网卡 MAC",
  serviceRunning: "Windows 系统服务运行中",
  userMode: "普通用户模式运行",
  Running: "系统级 root 守护进程运行中（支持锁屏自动解锁）",
  InstalledNotRunning: "已安装 plist，正在等待守护进程拉起",
  Off: "未安装（点击右侧一键启用，仅需输入一次本机管理员密码）",
  NotInstalled: "建议移入「应用程序」文件夹后启用",
  NeedsApproval: "需要审批",
};

export function HostReadinessCard() {
  if (!isDesktopCustomAvailable()) return null;
  return <HostReadinessCardInner />;
}

function HostReadinessCardInner() {
  const [report, setReport] = useState<ReadinessReport | null>(null);
  const [chroma444, setChroma444] = useState<Chroma444Status | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const refresh = useCallback(async () => {
    try {
      setError(null);
      const [rep, c444] = await Promise.all([
        phase2Api.readinessCheck(),
        phase2Api.chroma444Status().catch(() => null),
      ]);
      setReport(rep);
      setChroma444(c444);
    } catch (e) {
      setError(String(e));
    }
  }, []);

  useEffect(() => {
    void refresh();
    const timer = window.setInterval(() => void refresh(), 3000);
    const onFocus = () => void refresh();
    window.addEventListener("focus", onFocus);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener("focus", onFocus);
    };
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

  const toggleChroma444 = async (on: boolean) => {
    setBusy(true);
    setError(null);
    try {
      const next = await phase2Api.chroma444Set(on);
      setChroma444(next);
    } catch (e) {
      setError(String(e));
    } finally {
      setBusy(false);
    }
  };

  if (!report) return null;

  const isMac = report.platform === "mac";
  const daemonOn = report.daemonStatus === "Running" || report.daemonStatus === "InstalledNotRunning";
  const macPermMissing =
    isMac &&
    report.items.some((i) => (i.id === "screenPermission" || i.id === "inputPermission") && !i.ok);

  return (
    <section className="group">
      <h2 className="group-title">无人值守与锁屏解锁</h2>
      <div className="rows">
        {macPermMissing && (
          <div className="alert warn" role="alert" style={{ margin: "4px 0 8px" }}>
            <span className="alert-text">
              请在「系统设置 → 隐私与安全性」开启屏幕录制与辅助功能权限；若从旧版无签名包升级后开关失效，请选中 Airhand 点下方{" "}
              <strong>“−”</strong> 删除再重新 <strong>“+”</strong> 添加并重启（此后固定证书覆盖更新将永久保留权限）。
            </span>
          </div>
        )}
        {report.items.map((item) => {
          const isMacDaemon = isMac && item.id === "unlockDaemon";
          const friendlyDetail = DETAIL_TEXT[item.detail] ?? item.detail;
          return (
            <div className="row" key={item.id}>
              <div className="row-text">
                <div className="row-title">{LABELS[item.id] ?? item.id}</div>
                <div className="row-desc">{friendlyDetail}</div>
              </div>
              <div className="row-control custom-form-row">
                {isMac && item.id === "screenPermission" && !item.ok && (
                  <button
                    className="ghost-btn small"
                    onClick={() => hostAction({ cmd: "openPermission", pane: "screen" })}
                  >
                    打开设置
                  </button>
                )}
                {isMac && item.id === "inputPermission" && !item.ok && (
                  <button
                    className="ghost-btn small"
                    onClick={() => hostAction({ cmd: "openPermission", pane: "input" })}
                  >
                    打开设置
                  </button>
                )}
                {isMacDaemon && (
                  <button
                    className={daemonOn ? "ghost-btn small" : "primary-btn small"}
                    disabled={busy}
                    onClick={() => void toggleDaemon(!daemonOn)}
                  >
                    {busy ? "处理中…" : daemonOn ? "停用" : "一键启用"}
                  </button>
                )}
                <span className={`status-pill ${item.ok ? "good" : "warn"}`}>
                  <span className="dot" />
                  {item.ok ? "就绪" : "待配置"}
                </span>
              </div>
            </div>
          );
        })}
        {chroma444?.supported && (
          <div className="row">
            <div className="row-text">
              <div className="row-title">HEVC 4:4:4 无色度抽样（超清文字）</div>
              <div className="row-desc">
                {chroma444.active
                  ? "已启用：保留完整 RGB 彩色像素细节（红/蓝小字无彩边模糊，带宽约增 30%；仅需控制端支持 HEVC 4:4:4 解码）"
                  : "关闭时使用高兼容 4:2:0；开启后在 H.265 原始画质下消除彩色小字边缘发虚"}
              </div>
            </div>
            <div className="row-control custom-form-row">
              <button
                type="button"
                className={chroma444.enabled ? "ghost-btn small" : "primary-btn small"}
                disabled={busy}
                onClick={() => void toggleChroma444(!chroma444.enabled)}
              >
                {chroma444.enabled ? "关闭 4:4:4" : "开启 4:4:4"}
              </button>
              <span className={`status-pill ${chroma444.active ? "good" : "muted"}`}>
                <span className="dot" />
                {chroma444.active ? "4:4:4" : "4:2:0"}
              </span>
            </div>
          </div>
        )}
        {report.lanIps.length > 0 && (
          <div className="row">
            <div className="row-text">
              <div className="row-title">本机局域网 / Tailscale 地址</div>
              <div className="row-desc">{report.lanIps.join(" · ")}</div>
            </div>
            <div className="row-control">
              <button className="ghost-btn small" disabled={busy} onClick={() => void refresh()}>
                刷新状态
              </button>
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
