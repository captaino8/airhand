import { useEffect, useId, useState } from "react";
import { setSessionOverrides } from "../lib/actions";
import { api } from "../lib/api";
import { useT } from "../lib/i18n";
import { SHORTCUT_MODES } from "../lib/keyboard-lock";
import { OS } from "../lib/platform";
import { parseSessionOverrides, type SessionDefaults, type SessionOverrides } from "../lib/session-defaults";
import { lookupDevicePref, store, useStore } from "../lib/store";

const DESKTOP = api.kind === "desktop";
type Item = { [K in keyof SessionDefaults]: { key: K; values: readonly SessionDefaults[K][] } }[keyof SessionDefaults];
const ITEMS: Item[] = [
  { key: "clipboard", values: [true, false] },
  ...(DESKTOP ? [{ key: "autoFullscreen", values: [true, false] } as const] : []),
  ...(DESKTOP && (OS === "win" || OS === "mac") ? [{ key: "shortcuts", values: SHORTCUT_MODES } as const] : []),
];

function useValueText() {
  const t = useT();
  return (v: SessionDefaults[keyof SessionDefaults]) =>
    typeof v === "boolean" ? t(v ? "sessionDefaults.on" : "sessionDefaults.off") : t(`shortcuts.${v}`);
}

/** 设置 → 通用 → 新会话 */
export function SessionDefaultRows() {
  const t = useT();
  const text = useValueText();
  const id = useId();
  const defaults = useStore((s) => s.sessionDefaults);
  return ITEMS.map(({ key, values }) => (
    <div className="row" key={key}>
      <div className="row-text">
        <label className="row-title" htmlFor={`${id}-${key}`}>{t(`sessionDefaults.${key}`)}</label>
        <div className="row-desc">{t(`sessionDefaults.${key}Hint`)}</div>
      </div>
      <div className="row-control">
        <select id={`${id}-${key}`} className="custom-input" value={String(defaults[key])}
          onChange={(e) => store.setSessionDefaults({ [key]: values.find((v) => String(v) === e.target.value) })}>
          {values.map((v) => <option key={String(v)} value={String(v)}>{text(v)}</option>)}
        </select>
      </div>
    </div>
  ));
}

export const savedOverrides = (hostKey: string | null | undefined, code: string | null): SessionOverrides =>
  parseSessionOverrides(lookupDevicePref(hostKey, code)?.session) ?? {};

/** 一台设备的覆盖。只编辑，由所在的弹窗保存。 */
export function SessionOverrideFields({ value: own, onChange: save }: {
  value: SessionOverrides; onChange: (next: SessionOverrides) => void;
}) {
  const t = useT();
  const text = useValueText();
  const defaults = useStore((s) => s.sessionDefaults);
  return (
    <>
      {ITEMS.map(({ key, values }) => (
        <label className="field" key={key}>
          <span className="field-label">{t(`sessionDefaults.${key}`)}</span>
          <select className="custom-input" value={own[key] == null ? "" : String(own[key])}
            onChange={(e) => {
              const { [key]: _, ...rest } = own;
              const value = values.find((v) => String(v) === e.target.value);
              save(value === undefined ? rest : { ...rest, [key]: value });
            }}>
            <option value="">{t("sessionDefaults.follow", { value: text(defaults[key]) })}</option>
            {values.map((v) => <option key={String(v)} value={String(v)}>{text(v)}</option>)}
          </select>
        </label>
      ))}
      <div className="custom-form-row" style={{ justifyContent: "space-between" }}>
        <span className="field-hint">{t("sessionDefaults.next")}</span>
        <button type="button" className="ghost-btn small" disabled={Object.keys(own).length === 0} onClick={() => save({})}>
          {t("sessionDefaults.followAll")}
        </button>
      </div>
    </>
  );
}

export function SessionOverrideDialog({ title, hostKey, code, onClose }: {
  title: string; hostKey?: string | null; code: string | null; onClose: () => void;
}) {
  const t = useT();
  const [draft, setDraft] = useState(() => savedOverrides(hostKey, code));
  const id = useId();
  useEffect(() => {
    const key = (e: KeyboardEvent) => { if (e.key === "Escape") onClose(); };
    window.addEventListener("keydown", key);
    return () => window.removeEventListener("keydown", key);
  }, [onClose]);
  return (
    <div className="custom-modal-backdrop" onClick={onClose}>
      <div className="custom-modal" role="dialog" aria-modal="true" aria-labelledby={id} onClick={(e) => e.stopPropagation()}>
        <h3 id={id}>{t("sessionDefaults.title")} · {title}</h3>
        <SessionOverrideFields value={draft} onChange={setDraft} />
        <div className="custom-form-row" style={{ justifyContent: "flex-end" }}>
          <button type="button" className="ghost-btn small" onClick={onClose}>{t("confirm.cancel")}</button>
          <button type="button" className="primary-btn small" autoFocus onClick={() => {
            setSessionOverrides(hostKey, code, draft);
            onClose();
          }}>{t("sessionDefaults.save")}</button>
        </div>
      </div>
    </div>
  );
}
