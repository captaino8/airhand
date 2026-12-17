import { useEffect, useId, useRef, useState } from "react";
import { watchLocalScreen } from "../lib/actions";
import type { Codec, QualitySettings, VirtualDisplaySettings } from "../lib/api";
import { useT } from "../lib/i18n";
import { CODEC_PRIORITY, codecUsable } from "../lib/codec";
import { screenResolution } from "../lib/connection-form";
import { ENHANCE_LEVELS } from "../lib/enhance";
import { CODEC_LABEL, PRESETS, codecHint, matchPreset, presetDesc, presetName, presetSettings, type PresetId } from "../lib/presets";
import type { RemoteSession } from "../lib/session";
import { store, useSession, useStore } from "../lib/store";
import { isDesktopCustomAvailable, phase2Api } from "../custom/phase2-api";
import { IconInfo } from "./Icons";
import { Popover } from "./Popover";

const FPS = [30, 60, 90, 120, 144];
const QUICK_BITRATES = [8000, 14000, 30000, 50000];
const DISPLAY_PRESET_IDS: PresetId[] = ["saver", "balanced", "smooth", "hd", "native"];

interface HostResOption {
  id: string;
  label: string;
  sub: string;
  width: number;
  height: number;
  scale: number;
}

/** 参考 UU 远程精选的被控端分辨率（macOS 自动按 2× Retina HiDPI 渲染，Windows 自动按 200%/100% DPI 适配） */
const HOST_RES_OPTIONS: HostResOption[] = [
  { id: "2k-hi", label: "2560 × 1440", sub: "2K · Retina", width: 5120, height: 2880, scale: 200 },
  { id: "1080-hi", label: "1920 × 1080", sub: "1080p · Retina", width: 3840, height: 2160, scale: 200 },
  { id: "1680-hi", label: "1680 × 1050", sub: "16:10 · Retina", width: 3360, height: 2100, scale: 200 },
  { id: "1440-hi", label: "1440 × 900", sub: "16:10 · Retina", width: 2880, height: 1800, scale: 200 },
  { id: "2k-1x", label: "2560 × 1440", sub: "标准 1×", width: 2560, height: 1440, scale: 100 },
  { id: "1080-1x", label: "1920 × 1080", sub: "标准 1×", width: 1920, height: 1080, scale: 100 },
];

/** 没有 label 的是"原始分辨率"（文字随界面语言） */
const RES: { v: number; label?: string }[] = [
  { v: 720, label: "720p" },
  { v: 1080, label: "1080p" },
  { v: 1440, label: "1440p" },
  { v: 2160, label: "4K" },
  { v: 0 },
];

// 码率滑块使用对数刻度：0.5 ~ 100 Mbps（与协议里 QualitySettings 的上限 100_000 kbps 一致）
const MIN_KBPS = 500;
const MAX_KBPS = 100000;
const toSlider = (kbps: number) => (Math.log(kbps / MIN_KBPS) / Math.log(MAX_KBPS / MIN_KBPS)) * 100;
const fromSlider = (v: number) => {
  const k = MIN_KBPS * Math.pow(MAX_KBPS / MIN_KBPS, v / 100);
  return k >= 10000 ? Math.round(k / 1000) * 1000 : Math.round(k / 100) * 100;
};
export const fmtKbps = (k: number) =>
  k >= 1000 ? `${(k / 1000).toFixed(k >= 10000 ? 0 : 1)} Mbps` : `${Math.round(k)} kbps`;

/**
 * 左边一列的名称。有说明的带一个 ⓘ，鼠标停在名称上显示说明：说明文字不再平铺在面板里，窗口矮时也放得下。
 * `htmlFor`：点名称就切换右边的开关
 */
function Label({ text, hint, htmlFor }: { text: string; hint?: string; htmlFor?: string }) {
  return (
    <label className="qp-label" title={hint} htmlFor={htmlFor}>
      {text}
      {hint && <IconInfo size={12} />}
    </label>
  );
}

/**
 * 画质面板：预设一行，下面是发给对方的各项设置（左名称 / 右控件，一项一行），最后是只影响本机显示的画面增强
 * （光标怎么显示在工具栏的鼠标菜单里，见 SessionView）。
 * 标题与底部的编码器信息固定，中间放不下时滚动（高度上限见 Popover 的 --pop-max-h）
 */
export function QualityPanel({ s, onClose }: { s: RemoteSession; onClose: () => void }) {
  const t = useT();
  useSession(s);
  const decoders = useStore((st) => st.decoders);
  const enhance = useStore((st) => st.enhance);
  const [draftKbps, setDraftKbps] = useState(s.settings.bitrateKbps);
  const [localScreenSize, setLocalScreenSize] = useState(screenResolution);
  const timer = useRef<number | undefined>(undefined);
  const pendingKbps = useRef<number | null>(null);
  const adaptiveId = useId();
  const cur = s.settings;
  const preset = matchPreset(cur);
  const vd = !s.extension ? s.virtualDisplay : null;
  const vdBusy = vd?.state === "applying" || vd?.state === "shared";

  useEffect(() => watchLocalScreen(setLocalScreenSize), []);
  useEffect(() => setDraftKbps(cur.bitrateKbps), [cur.bitrateKbps]);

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
    // 切换被控端真实分辨率时取消串流短边压制，确保 Retina / 2K 画面点对点不发糊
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
  const encoderLine =
    s.encoder &&
    t("quality.encoder", {
      name: s.encoder.name,
      kind: s.encoder.hardware ? t("quality.hardware") : t("quality.software"),
      size: `${s.encoder.width}×${s.encoder.height}`,
    });

  return (
    <Popover className="quality-panel" onClose={onClose}>
      <div className="qp-head pop-title">画质与分辨率</div>

      <div className="qp-body">
        <div className="segmented wrap" role="group" aria-label={t("quality.preset")}>
          {visiblePresets.map((p) => (
            <button
              key={p.id}
              className={activePreset === p.id ? "active" : ""}
              title={presetDesc(p.id)}
              onClick={() => {
                const next = presetSettings(p.id, cur.codec);
                // 当被控端支持真实分辨率切换时，清晰度预设只调节码率与帧率，不把刚切好的 Retina 分辨率压回 1080p
                s.updateSettings(vd ? { ...next, maxShort: 0 } : next);
              }}
            >
              {presetName(p.id)}
            </button>
          ))}
          <button className={activePreset === null ? "active" : ""} disabled>
            {t("quality.custom")}
          </button>
        </div>

        {vd && (
          <div className="qp-host-res">
            <div className="qp-section-row">
              <span className="qp-section-label">被控端分辨率</span>
              <span className={`qp-res-status ${vd.state}`}>
                {vd.state === "applying"
                  ? "切换中…"
                  : vd.state === "failed"
                    ? "当前显示器不支持该尺寸"
                    : vd.state === "shared"
                      ? "多人共用不可切换"
                      : vd.width > 0
                        ? `当前 ${vd.width}×${vd.height}${vd.scale >= 150 ? " · 2× Retina" : vd.scale === 100 ? " · 1×" : ""}`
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
                    scale: 1,
                    follow: true,
                  })
                }
              >
                <span className="qp-res-main">跟随本机屏幕</span>
                <span className="qp-res-sub">自动匹配比例 · Retina</span>
              </button>
              <button
                type="button"
                className={`qp-res-chip mode ${!vd.settings.follow && vd.settings.width === 0 ? "active" : ""}`}
                disabled={vdBusy}
                onClick={() =>
                  applyHostResolution({ width: 0, height: 0, scale: 0, follow: false })
                }
              >
                <span className="qp-res-main">跟随被控端默认</span>
                <span className="qp-res-sub">还原默认分辨率</span>
              </button>
            </div>

            <div className="qp-res-grid">
              {HOST_RES_OPTIONS.map((opt) => {
                const active =
                  !vd.settings.follow &&
                  vd.settings.width === opt.width &&
                  vd.settings.height === opt.height &&
                  vd.settings.scale === opt.scale;
                return (
                  <button
                    key={opt.id}
                    type="button"
                    className={`qp-res-chip ${active ? "active" : ""}`}
                    disabled={vdBusy}
                    onClick={() =>
                      applyHostResolution({
                        width: opt.width,
                        height: opt.height,
                        scale: opt.scale,
                        follow: false,
                      })
                    }
                  >
                    <span className="qp-res-main">{opt.label}</span>
                    <span className="qp-res-sub">{opt.sub}</span>
                  </button>
                );
              })}
            </div>
          </div>
        )}

        <div className="qp-grid">
          {!vd && (
            <>
              <Label text={t("quality.resolution")} />
              <div className="segmented">
                {RES.map((r) => (
                  <button key={r.v} className={cur.maxShort === r.v ? "active" : ""} onClick={() => apply({ maxShort: r.v })}>
                    {r.label ?? t("quality.native")}
                  </button>
                ))}
              </div>
            </>
          )}

          <Label text={t("quality.fps")} />
          <div className="segmented">
            {FPS.map((f) => (
              <button key={f} className={cur.fps === f ? "active" : ""} onClick={() => apply({ fps: f })}>
                {f}
              </button>
            ))}
          </div>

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
            {CODEC_PRIORITY.map((c) => {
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
                  {CODEC_LABEL[c]}
                </button>
              );
            })}
          </div>

          {/* 本机显示的偏好，不发给对方；所有连接通用（见 store.ts） */}
          <div className="qp-section">{t("quality.local")}</div>
          <Label text={t("quality.enhance")} hint={t("quality.enhance.hint")} />
          <div className="segmented">
            {ENHANCE_LEVELS.map((l) => (
              <button
                key={l}
                className={enhance === l ? "active" : ""}
                onClick={() => {
                  store.setEnhance(l);
                  if (isDesktopCustomAvailable()) {
                    void phase2Api.qualityPrefsSave({ enhance: l }).catch(() => {});
                  }
                }}
              >
                {t(`quality.enhance.${l}`)}
              </button>
            ))}
          </div>
        </div>
      </div>

      {encoderLine && (
        <div className="qp-foot" title={encoderLine}>
          {encoderLine}
        </div>
      )}
    </Popover>
  );
}
