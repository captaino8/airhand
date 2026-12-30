import { useLayoutEffect, useRef, useState, type PointerEvent } from "react";
import { createPortal } from "react-dom";
import { Stroke, type Tool } from "../lib/annotation";
import { useT } from "../lib/i18n";
import type { RemoteSession } from "../lib/session";
import {
  IconArrow, IconClose, IconEllipse, IconLine, IconPencil, IconRectangle, IconToolbar, IconTrash, IconUndo,
} from "./Icons";
import { useToolbar } from "./useToolbar";

const TOOLS = { pen: IconPencil, line: IconLine, arrow: IconArrow, rectangle: IconRectangle, ellipse: IconEllipse };
const TOOL_LIST = Object.keys(TOOLS) as Tool[];
const COLORS = { red: 0xff4254, yellow: 0xffd33d, green: 0x32da83, blue: 0x38baff };
const hexColor = (c: number) => `#${c.toString(16).padStart(6, "0")}`;
type Color = keyof typeof COLORS;
type Props = { s: RemoteSession; screen: HTMLElement };
let lastAnnotationPrefs: { tool: Tool; color: Color; thick: boolean; top: boolean } = {
  tool: "pen",
  color: "red",
  thick: false,
  top: false,
};

export function AnnotationToggle({ s, screen }: Props) {
  const t = useT();
  if (!s.canAnnotate) return null;
  return (
    <button type="button" className="tb-btn icon" aria-pressed={s.annotating}
      title={t("annotation.title")} aria-label={t("annotation.title")}
      onClick={() => {
        s.setAnnotating(!s.annotating);
        screen.focus({ preventScroll: true });
      }}>
      <IconPencil size={17} />
    </button>
  );
}

/** 主窗口和独立显示器各有一个画板。浮条不在画面里，缩放或滚动时不会跟着走。 */
export function AnnotationPanel({ s, screen }: Props) {
  const t = useT();
  const [tool, setToolState] = useState<Tool>(() => lastAnnotationPrefs.tool);
  const [color, setColorState] = useState<Color>(() => lastAnnotationPrefs.color);
  const [thick, setThickState] = useState(() => lastAnnotationPrefs.thick);
  const [top, setTopState] = useState(() => lastAnnotationPrefs.top);
  const setTool = (v: Tool) => { lastAnnotationPrefs.tool = v; setToolState(v); };
  const setColor = (v: Color) => { lastAnnotationPrefs.color = v; setColorState(v); };
  const setThick = (v: boolean) => { lastAnnotationPrefs.thick = v; setThickState(v); };
  const setTop = (v: boolean) => { lastAnnotationPrefs.top = v; setTopState(v); };
  const bar = useToolbar();
  const generation = s.annotationGeneration;
  const exit = () => {
    s.setAnnotating(false);
    screen.focus({ preventScroll: true });
  };
  const move = t(top ? "annotation.bottom" : "annotation.top");
  const separator = <span className="tb-sep" role="separator" aria-orientation="vertical" />;
  return (
    <>
      {createPortal(
        <DrawingSurface key={generation} s={s} screen={screen} generation={generation}
          tool={tool} color={COLORS[color]} thick={thick} onSelectTool={setTool} />, screen,
      )}
      <div className="custom-stage-pill custom-stage-info" style={{ pointerEvents: "none" }}>
        <span>标注模式 · 1–5 切换工具 · 按 Esc 退出</span>
      </div>
      <div ref={bar} className={`annotation-tools ${top ? "top" : ""}`} role="toolbar"
        aria-label={t("annotation.title")} {...{ focusgroup: "toolbar wrap" }}>
        <div role="group" aria-label={t("annotation.tool")}>
          {(Object.keys(TOOLS) as Tool[]).map((name) => {
            const Icon = TOOLS[name];
            const label = t(`annotation.${name}`);
            return (
              <button key={name} type="button" className="tb-btn icon" aria-pressed={tool === name}
                aria-label={label} title={label} onClick={() => setTool(name)}>
                <Icon />
              </button>
            );
          })}
        </div>
        {separator}
        <div role="group" aria-label={t("annotation.color")}>
          {(Object.keys(COLORS) as Color[]).map((name) => (
            <button key={name} type="button" className="tb-btn icon" aria-pressed={color === name}
              aria-label={t(`annotation.${name}`)} title={t(`annotation.${name}`)} onClick={() => setColor(name)}>
              <span className="ink-color" style={{ background: hexColor(COLORS[name]) }} />
            </button>
          ))}
          <button type="button" className="tb-btn icon" aria-pressed={thick} aria-label={t("annotation.thick")}
            title={t("annotation.thick")} onClick={() => setThick(!thick)}>
            <IconLine strokeWidth={5} />
          </button>
        </div>
        {separator}
        <div role="group" aria-label={t("annotation.edit")}>
          <button type="button" className="tb-btn icon" aria-label={t("annotation.undo")} title={t("annotation.undo")}
            aria-keyshortcuts="Control+Z Meta+Z" onClick={() => s.annotate(generation, { type: "undo" })}><IconUndo /></button>
          <button type="button" className="tb-btn icon" aria-label={t("annotation.clear")} title={t("annotation.clear")}
            onClick={() => s.annotate(generation, { type: "clear" })}><IconTrash /></button>
          <button type="button" className="tb-btn icon" aria-label={move} title={move}
            onClick={() => setTop(!top)}><IconToolbar edge={top ? "bottom" : "top"} /></button>
          <button type="button" className="tb-btn" title={t("annotation.exitHint")} onClick={exit}>
            <IconClose size={16} />{t("annotation.exit")}
          </button>
        </div>
      </div>
    </>
  );
}

/** 拖动只画本地预览，松开时提交一笔。之后看到的是真正从远端桌面采集回来的笔迹。 */
function DrawingSurface({ s, screen, generation, tool, color, thick, onSelectTool }: Props & {
  generation: number; tool: Tool; color: number; thick: boolean; onSelectTool: (t: Tool) => void;
}) {
  const drag = useRef<{ id: number; canvas: HTMLCanvasElement; stroke: Stroke } | null>(null);
  const [preview, setPreview] = useState<React.ReactNode>(null);
  const [hover, setHover] = useState<{ x: number; y: number; size: number } | null>(null);
  const cancel = () => {
    drag.current = null;
    setPreview(null);
  };
  useLayoutEffect(() => {
    const doc = screen.ownerDocument;
    const key = (e: KeyboardEvent) => {
      if (e.defaultPrevented || e.isComposing || doc.querySelector(".popover, dialog[open]")) return;
      if (!e.ctrlKey && !e.metaKey && !e.altKey && e.key >= "1" && e.key <= String(TOOL_LIST.length)) {
        const picked = TOOL_LIST[Number(e.key) - 1];
        if (picked) {
          e.preventDefault();
          e.stopPropagation();
          onSelectTool(picked);
          return;
        }
      }
      const undo = (e.ctrlKey || e.metaKey) && !e.shiftKey && e.code === "KeyZ";
      if (!undo && e.key !== "Escape") return;
      e.preventDefault();
      e.stopPropagation();
      if (e.repeat && !undo) return;
      if (drag.current) cancel();
      else if (undo) s.annotate(generation, { type: "undo" });
      else s.setAnnotating(false);
    };
    doc.addEventListener("keydown", key);
    doc.defaultView?.addEventListener("blur", cancel);
    return () => {
      doc.removeEventListener("keydown", key);
      doc.defaultView?.removeEventListener("blur", cancel);
    };
  }, [s, screen, generation, onSelectTool]);

  const sample = (e: PointerEvent, finish = false) => {
    const d = drag.current;
    if (!d || d.id !== e.pointerId) return;
    const { canvas, stroke } = d;
    const rect = canvas.getBoundingClientRect();
    if (canvas.parentElement !== screen || rect.width <= 0 || rect.height <= 0) return cancel();
    stroke.add(e.clientX, e.clientY, rect);
    if (finish) {
      const action = stroke.finish();
      if (action) s.annotate(generation, action);
      return cancel();
    }
    const { left, top, width, height } = canvas.style;
    const points = stroke.path().map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
    setPreview(
      <svg style={{ left, top, width, height }} viewBox={`0 0 ${stroke.display.width} ${stroke.display.height}`}
        preserveAspectRatio="none" fill="none" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
        <polyline points={points} stroke="#242424" strokeWidth={stroke.width + 2} />
        <polyline points={points} stroke={hexColor(stroke.color)} strokeWidth={stroke.width} />
      </svg>,
    );
  };
  const updateHover = (e: PointerEvent) => {
    if (drag.current || e.pointerType === "touch") {
      if (hover) setHover(null);
      return;
    }
    const target = s.annotationTarget(screen, e.clientX, e.clientY);
    if (!target) {
      if (hover) setHover(null);
      return;
    }
    const hostRect = e.currentTarget.getBoundingClientRect();
    const canvasRect = target.canvas.getBoundingClientRect();
    const strokeW = new Stroke(target.display, tool, color, thick).width;
    const cssScale = canvasRect.width > 0 ? canvasRect.width / Math.max(1, target.display.width) : 1;
    const size = Math.max(6, Math.min(28, Math.round(strokeW * cssScale) + 2));
    setHover({ x: e.clientX - hostRect.left, y: e.clientY - hostRect.top, size });
  };
  return (
    <div className="annotation-surface"
      onPointerDown={(e) => {
        e.preventDefault();
        if (!e.isPrimary || e.button !== 0 || drag.current) return;
        const target = s.annotationTarget(screen, e.clientX, e.clientY);
        if (!target) return;
        e.currentTarget.setPointerCapture(e.pointerId);
        screen.focus({ preventScroll: true });
        setHover(null);
        drag.current = { id: e.pointerId, canvas: target.canvas, stroke: new Stroke(target.display, tool, color, thick) };
        sample(e);
      }}
      onPointerMove={(e) => {
        if (drag.current) sample(e);
        else updateHover(e);
      }}
      onPointerLeave={() => setHover(null)}
      onPointerUp={(e) => sample(e, true)}
      onPointerCancel={(e) => { if (drag.current?.id === e.pointerId) cancel(); }}
      onLostPointerCapture={(e) => { if (drag.current?.id === e.pointerId) cancel(); }}>
      {preview}
      {hover && !drag.current && (
        <span
          className={`annotation-cursor ${tool === "pen" ? "pen" : "shape"}`}
          style={{
            left: `${hover.x}px`,
            top: `${hover.y}px`,
            width: `${hover.size}px`,
            height: `${hover.size}px`,
            background: tool === "pen" ? hexColor(color) : "transparent",
            borderColor: hexColor(color),
          }}
          aria-hidden
        />
      )}
    </div>
  );
}
