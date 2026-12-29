import { useEffect, useId, useRef, useState } from "react";
import { watchLocalScreen } from "../lib/actions";
import type { Codec, QualitySettings, VirtualDisplaySettings } from "../lib/api";
import { useT } from "../lib/i18n";
import { CODEC_CHOICES, CODEC_PRIORITY, codecUsable } from "../lib/codec";
import { localScreenScale, screenResolution } from "../lib/connection-form";
import { effectiveScale, isReduced } from "../lib/host-resolution";
import { ENHANCE_LEVELS } from "../lib/enhance";
import { CODEC_LABEL, PRESETS, codecHint, matchPreset, presetDesc, presetName, presetSettings, type PresetId } from "../lib/presets";
import type { RemoteSession } from "../lib/session";
import { store, useSession, useStore } from "../lib/store";
import { IconInfo } from "./Icons";
import { Popover } from "./Popover";

const FPS = [30, 60, 90, 120, 144];
const QUICK_BITRATES = [8000, 14000, 30000, 50000];
const DISPLAY_PRESET_IDS: PresetId[] = ["saver", "balanced", "smooth", "hd", "native"];

interface CuratedHostRes {
  id: string;
  title: string;
  logical: string;
  w1x: number;
  h1x: number;
  w2x: number;
  h2x: number;
  /** 仅原生 1× 像素尺寸（如 4K/5K 原生像素），不与 1080p@2× / 2K@2× 冲突 */
  nativeOnly?: boolean;
}

const WIN_SCALES = [
  { v: 1, label: "自动" },
  { v: 100, label: "100%" },
  { v: 125, label: "125%" },
  { v: 150, label: "150%" },
  { v: 200, label: "200%" },
] as const;

/** 精选 6 档常用分辨率（含 4K / 5K）；macOS 支持独立 Retina 2× 开关，Windows 支持直接切换 DPI 缩放 */
const CURATED_RES: CuratedHostRes[] = [
  { id: "1080p", title: "1080p", logical: "1920×1080", w1x: 1920, h1x: 1080, w2x: 3840, h2x: 2160 },
  { id: "2k", title: "2K", logical: "2560×1440", w1x: 2560, h1x: 1440, w2x: 5120, h2x: 2880 },
  { id: "4k", title: "4K 原生", logical: "3840×2160", w1x: 3840, h1x: 2160, w2x: 3840, h2x: 2160, nativeOnly: true },
  { id: "5k", title: "5K 原生", logical: "5120×2880", w1x: 5120, h1x: 2880, w2x: 5120, h2x: 2880, nativeOnly: true },
  { id: "1610", title: "16:10", logical: "1680×1050", w1x: 1680, h1x: 1050, w2x: 3360, h2x: 2100 },
  { id: "mbp", title: "Mac 16:10", logical: "1440×900", w1x: 1440, h1x: 900, w2x: 2880, h2x: 1800 },
];

const RES: { v: number; label?: string }[] = [
  { v: 720, label: "720p" },
  { v: 1080, label: "1080p" },
  { v: 1440, label: "1440p" },
  { v: 2160, label: "4K" },
  { v: 0 },
];

const MIN_KBPS = 500;
const MAX_KBPS = 100000;
const toSlider = (kbps: number) => (Math.log(kbps / MIN_KBPS) / Math.log(MAX_KBPS / MIN_KBPS)) * 100;
const fromSlider = (v: number) => {
  const k = MIN_KBPS * Math.pow(MAX_KBPS / MIN_KBPS, v / 100);
  return k >= 10000 ? Math.round(k / 1000) * 1000 : Math.round(k / 100) * 100;
};
export const fmtKbps = (k: number) =>
  k >= 1000 ? `${(k / 1000).toFixed(k >= 10000 ? 0 : 1)} Mbps` : `${Math.round(k)} kbps`;

function Label({ text, hint, htmlFor }: { text: string; hint?: string; htmlFor?: string }) {
  return (
    <label className="qp-label" title={hint} htmlFor={htmlFor}>
      {text}
      {hint && <IconInfo size={12} />}
    </label>
  );
}

/**
 * 现代风格「画质与分辨率」面板：
 * * 顶部一行实时生效遥测条（所见即所得）+ 账号/本机记住标识；
 * * 首屏仅保留 3 个最高频操作（清晰度模式、帧率、远端分辨率），免滚动 1 秒完成调节；
 * * 低频参数（码率上限、自适应码率、编码格式、画面增强）收敛至可展开的「高级设置」抽屉。
 */
export function QualityPanel({ s, onClose }: { s: RemoteSession; onClose: () => void }) {
  const t = useT();
  useSession(s);
  const decoders = useStore((st) => s.nativeAvailable ? st.decoders : st.webDecoders);
  const enhance = useStore((st) => st.enhance);
  const accountSignedIn = useStore((st) => st.accountSignedIn);
  const [draftKbps, setDraftKbps] = useState(s.settings.bitrateKbps);
  const [localScreenSize, setLocalScreenSize] = useState(screenResolution);
  const [retina2x, setRetina2x] = useState(() => (effectiveScale(s.virtualDisplay) || 200) >= 150);
  const [winScale, setWinScale] = useState<number>(() => s.virtualDisplay?.settings.scale || 1);
  const [showAdvanced, setShowAdvanced] = useState(false);
  const timer = useRef<number | undefined>(undefined);
  const pendingKbps = useRef<number | null>(null);
  const adaptiveId = useId();
  const retinaId = useId();

  const cur = s.settings;
  const preset = matchPreset(cur);
  const vd = !s.extension ? s.virtualDisplay : null;
  const vdBusy = vd?.state === "applying" || vd?.state === "shared";
  const isMacHost = `${s.hostPlatform ?? ""} ${s.hostOs ?? ""}`.toLowerCase().includes("mac");
  const isWinHost = `${s.hostPlatform ?? ""} ${s.hostOs ?? ""}`.toLowerCase().includes("win");

  useEffect(() => watchLocalScreen(setLocalScreenSize), []);
  useEffect(() => setDraftKbps(cur.bitrateKbps), [cur.bitrateKbps]);
  // 跟随主机、自动缩放时请求里没有百分比：开关照实际生效的缩放显示
  const vdScale = effectiveScale(vd);
  useEffect(() => {
    if (vdScale > 0) setRetina2x(vdScale >= 150);
  }, [vdScale]);
  useEffect(() => {
    if (vd && vd.settings.scale > 0) setWinScale(vd.settings.scale);
  }, [vd?.settings.scale]);

  const flushBitrate = () => {
    if (pendingKbps.current === null) return;
    const k = pendingKbps.current;
    pendingKbps.current = null;
    clearTimeout(timer.current);
    timer.current = undefined;
    s.updateSettings({ ...s.settings, bitrateKbps: k });
  };

  useEffect(() => () => flushBitrate(), [s]);

  const apply = (patch: Partial<QualitySettings>) => s.updateSettings({ ...s.settings, ...patch });
  const applyHostResolution = (next: VirtualDisplaySettings) => {
    if (!vd || vdBusy) return;
    if (s.settings.maxShort !== 0) {
      s.updateSettings({ ...s.settings, maxShort: 0 });
    }
    s.configureVirtualDisplay(next);
  };

  const visiblePresets = PRESETS.filter((p) => DISPLAY_PRESET_IDS.includes(p.id));
  const activePreset = vd
    ? (visiblePresets.find((p) => p.settings.fps === cur.fps && p.settings.bitrateKbps === cur.bitrateKbps)?.id ?? null)
    : preset;
  const codecOk = (c: Codec) => codecUsable(c, decoders, s.hostCodecs);
  // 高亮对方实际在用的格式（与工具栏一致）：请求的格式对方建不起来时会回退到 H.264
  const activeCodec = s.encoder?.codec ?? cur.codec;

  const liveMetrics = [
    s.encoder ? `${s.encoder.width}×${s.encoder.height}` : null,
    s.stats ? `${Math.round(s.stats.fps)}fps` : `${cur.fps}fps`,
    CODEC_LABEL[activeCodec],
    s.stats ? fmtKbps(s.stats.kbps) : fmtKbps(cur.bitrateKbps),
    s.stats?.rttMs != null ? `${Math.round(s.stats.rttMs)}ms` : null,
  ]
    .filter(Boolean)
    .join(" · ");

  const encoderLine =
    s.encoder &&
    t("quality.encoder", {
      name: s.encoder.name,
      kind: s.encoder.hardware ? t("quality.hardware") : t("quality.software"),
      size: `${s.encoder.width}×${s.encoder.height}`,
    });

  const matchCuratedRes = (opt: CuratedHostRes) => {
    if (!vd || vd.settings.follow) return false;
    const actualW = vd.width > 0 ? vd.width : vd.settings.width;
    const actualH = vd.height > 0 ? vd.height : vd.settings.height;
    const actualScale = vd.scale > 0 ? vd.scale : vd.settings.scale;
    if (isMacHost) {
      if (opt.nativeOnly) {
        return actualScale < 150 && actualW === opt.w1x && actualH === opt.h1x;
      }
      const is2x = actualScale >= 150;
      return is2x
        ? actualW === opt.w2x && actualH === opt.h2x
        : actualW === opt.w1x && actualH === opt.h1x;
    }
    return actualW === opt.w1x && actualH === opt.h1x;
  };

  return (
    <Popover className="quality-panel qp-modern" onClose={onClose}>
      <div className="qp-head pop-title qp-head-row">
        <span>画质与分辨率</span>
        <span className="qp-sync-badge" title="所有画质和分辨率选项自动保存">
          {accountSignedIn ? "已同步账号" : "已记住本机"}
        </span>
      </div>

      {liveMetrics && (
        <div className="qp-live-strip" title={encoderLine ?? undefined}>
          <span className="qp-live-dot" aria-hidden="true" />
          <span className="qp-live-text">{liveMetrics}</span>
        </div>
      )}

      <div className="qp-body">
        {/* 1. 清晰度模式（首屏核心） */}
        <div className="qp-block">
          <div className="qp-section-row">
            <span className="qp-section-label">清晰度模式</span>
            <span className="qp-res-status">
              {activePreset ? presetDesc(activePreset) : "自定义参数"}
            </span>
          </div>
          <div className="segmented" role="group" aria-label={t("quality.preset")}>
            {visiblePresets.map((p) => (
              <button
                key={p.id}
                className={activePreset === p.id ? "active" : ""}
                title={presetDesc(p.id)}
                onClick={() => {
                  const next = presetSettings(p.id, cur.codec);
                  s.updateSettings(vd ? { ...next, maxShort: 0 } : next);
                }}
              >
                {presetName(p.id)}
              </button>
            ))}
          </div>
        </div>

        {/* 2. 帧率（首屏核心） */}
        <div className="qp-block">
          <div className="qp-section-row">
            <span className="qp-section-label">帧率上限</span>
            <span className="qp-res-status">{cur.fps} FPS</span>
          </div>
          <div className="segmented">
            {FPS.map((f) => (
              <button key={f} className={cur.fps === f ? "active" : ""} onClick={() => apply({ fps: f })}>
                {f}
              </button>
            ))}
          </div>
        </div>

        {/* 3. 远端分辨率（首屏核心） */}
        {vd ? (
          <div className="qp-host-res">
            <div className="qp-section-row">
              <span className="qp-section-label">远端分辨率</span>
              <span className={`qp-res-status ${vd.state}`}>
                {vd.state === "applying"
                  ? "切换中…"
                  : vd.state === "failed"
                    ? "该显示器不支持此尺寸"
                    : vd.state === "scaleFailed"
                      ? "分辨率已生效（缩放比例不支持）"
                      : vd.state === "deferred"
                        ? "防窥模式期间已暂缓切换"
                        : vd.state === "shared"
                          ? "多人共用不可切换"
                          : vd.width > 0
                            ? `${isReduced(vd) ? "主机最高 " : ""}${vd.width}×${vd.height}${vd.scale >= 150 ? (isMacHost ? " · Retina" : ` · ${vd.scale}%`) : vd.scale > 0 && !isMacHost ? ` · ${vd.scale}%` : ""}`
                            : "点击即生效"}
              </span>
            </div>

            <div className="qp-res-modes">
              <button
                type="button"
                className={`qp-res-chip mode ${vd.settings.follow ? "active" : ""}`}
                disabled={vdBusy}
                onClick={() =>
                  applyHostResolution({
                    width: localScreenSize.width,
                    height: localScreenSize.height,
                    // Mac 被控端把 1（自动）当成优先 HiDPI，1x 的 4K 屏会只剩 1920×1080 的工作区
                    scale: isMacHost ? localScreenScale() : 1,
                    follow: true,
                  })
                }
              >
                <span className="qp-res-main">适配本机屏幕</span>
                <span className="qp-res-sub">自动匹配比例</span>
              </button>
              <button
                type="button"
                className={`qp-res-chip mode ${!vd.settings.follow && vd.settings.width === 0 ? "active" : ""}`}
                disabled={vdBusy}
                onClick={() =>
                  applyHostResolution({ width: 0, height: 0, scale: 0, follow: false })
                }
              >
                <span className="qp-res-main">主机原始分辨率</span>
                <span className="qp-res-sub">恢复主机默认</span>
              </button>
            </div>

            <div className="qp-res-grid qp-res-grid-3">
              {CURATED_RES.map((opt) => {
                const active = matchCuratedRes(opt);
                const use2x = isMacHost && retina2x && !opt.nativeOnly;
                return (
                  <button
                    key={opt.id}
                    type="button"
                    className={`qp-res-chip ${active ? "active" : ""}`}
                    disabled={vdBusy}
                    onClick={() =>
                      applyHostResolution({
                        width: use2x ? opt.w2x : opt.w1x,
                        height: use2x ? opt.h2x : opt.h1x,
                        scale: isMacHost ? (use2x ? 200 : 100) : winScale,
                        follow: false,
                      })
                    }
                  >
                    <span className="qp-res-main">{opt.title}</span>
                    <span className="qp-res-sub">{opt.logical}</span>
                  </button>
                );
              })}
            </div>

            {isWinHost && (
              <div className="qp-block" style={{ marginTop: 6 }}>
                <div className="qp-section-row">
                  <span className="qp-section-label">Windows 缩放 (DPI)</span>
                  <span className="qp-res-status">{winScale === 1 ? "自动推荐" : `${winScale}%`}</span>
                </div>
                <div className="segmented">
                  {WIN_SCALES.map((sc) => (
                    <button
                      key={sc.v}
                      type="button"
                      className={winScale === sc.v ? "active" : ""}
                      disabled={vdBusy}
                      onClick={() => {
                        setWinScale(sc.v);
                        if (vd && !vd.settings.follow && vd.settings.width > 0) {
                          applyHostResolution({ ...vd.settings, scale: sc.v });
                        }
                      }}
                    >
                      {sc.label}
                    </button>
                  ))}
                </div>
              </div>
            )}

            {isMacHost && (
              <div className="qp-retina-row">
                <label htmlFor={retinaId} className="qp-retina-label">
                  Retina 2× 锐利缩放
                  <span>文字更清晰（推荐）</span>
                </label>
                <input
                  id={retinaId}
                  type="checkbox"
                  className="switch"
                  checked={retina2x}
                  disabled={vdBusy}
                  onChange={(e) => {
                    const next2x = e.target.checked;
                    setRetina2x(next2x);
                    const matched = CURATED_RES.find(matchCuratedRes);
                    if (matched) {
                      applyHostResolution({
                        width: next2x ? matched.w2x : matched.w1x,
                        height: next2x ? matched.h2x : matched.h1x,
                        scale: next2x ? 200 : 100,
                        follow: false,
                      });
                    }
                  }}
                />
              </div>
            )}
          </div>
        ) : (
          <div className="qp-block">
            <div className="qp-section-row">
              <span className="qp-section-label">{t("quality.resolution")}</span>
            </div>
            <div className="segmented">
              {RES.map((r) => (
                <button key={r.v} className={cur.maxShort === r.v ? "active" : ""} onClick={() => apply({ maxShort: r.v })}>
                  {r.label ?? t("quality.native")}
                </button>
              ))}
            </div>
          </div>
        )}

        {/* 4. 高级参数折叠抽屉（默认收起，保持极简） */}
        <button
          type="button"
          className="qp-adv-toggle"
          aria-expanded={showAdvanced}
          onClick={() => setShowAdvanced((v) => !v)}
        >
          <span>高级参数（码率 / 编码 / 画面增强）</span>
          <span className="qp-adv-summary">
            {fmtKbps(cur.bitrateKbps)} · {CODEC_LABEL[activeCodec]} {showAdvanced ? "▴" : "▾"}
          </span>
        </button>

        {showAdvanced && (
          <div className="qp-grid qp-adv-body">
            <Label text={t("quality.bitrate")} hint={`0.5 ~ 100 Mbps · ${t("quality.idleHint")}`} />
            <div style={{ display: "grid", gap: 6 }}>
              <div className="qp-bitrate">
                <input
                  type="range"
                  min={0}
                  max={100}
                  step={0.5}
                  value={toSlider(draftKbps)}
                  aria-label={t("quality.bitrate")}
                  onChange={(e) => {
                    const k = fromSlider(Number(e.target.value));
                    setDraftKbps(k);
                    pendingKbps.current = k;
                    clearTimeout(timer.current);
                    timer.current = window.setTimeout(flushBitrate, 250);
                  }}
                  onPointerUp={flushBitrate}
                  onKeyUp={flushBitrate}
                />
                <span className="qp-value">{fmtKbps(draftKbps)}</span>
              </div>
              <div className="segmented">
                {QUICK_BITRATES.map((k) => (
                  <button
                    key={k}
                    type="button"
                    className={draftKbps === k ? "active" : ""}
                    onClick={() => {
                      pendingKbps.current = null;
                      clearTimeout(timer.current);
                      setDraftKbps(k);
                      apply({ bitrateKbps: k });
                    }}
                  >
                    {k / 1000}M
                  </button>
                ))}
              </div>
            </div>

            <Label text={t("quality.adaptive")} hint={t("quality.adaptiveHint")} htmlFor={adaptiveId} />
            <input
              id={adaptiveId}
              type="checkbox"
              className="switch"
              checked={cur.adaptive}
              onChange={(e) => apply({ adaptive: e.target.checked })}
            />

            <Label text={t("quality.codec")} />
            <div className="segmented">
              {CODEC_CHOICES.filter((c) => CODEC_PRIORITY.includes(c) || codecOk(c)).map((c) => {
                const ok = codecOk(c);
                const why = !decoders.includes(c) ? t("quality.noDecoder") : t("quality.noEncoder");
                return (
                  <button
                    key={c}
                    className={activeCodec === c ? "active" : ""}
                    disabled={!ok}
                    onClick={() => apply({ codec: c })}
                    title={ok ? codecHint(c) : why}
                  >
                    {c === "riv" ? "RIV 无损" : CODEC_LABEL[c]}
                  </button>
                );
              })}
            </div>

            <Label text={t("quality.enhance")} hint={t("quality.enhance.hint")} />
            <div className="segmented">
              {ENHANCE_LEVELS.map((l) => (
                <button
                  key={l}
                  className={enhance === l ? "active" : ""}
                  onClick={() => store.setEnhance(l)}
                >
                  {t(`quality.enhance.${l}`)}
                </button>
              ))}
            </div>
          </div>
        )}
      </div>

      {encoderLine && (
        <div className="qp-foot" title={encoderLine}>
          {encoderLine}
        </div>
      )}
    </Popover>
  );
}
