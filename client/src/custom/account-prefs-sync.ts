// Cloud account preference & per-device config synchronization.
// * Account-level preferences (`GET/PUT /api/v1/preferences`) sync default quality, enhance,
//   cursor/scroll/toolbar/route settings across desktop installs on the same account.
// * Per-device settings (`PATCH /api/v1/devices/:id` -> `config.desktop`) keep desktop and mobile
//   resolution/quality slots cleanly separated so mobile portrait never overwrites desktop Retina.
// * Never syncs host OS unlock passwords (those stay strictly in the local AES-256-GCM vault).

import type { QualitySettings, RoutePolicy, VirtualDisplaySettings } from "../lib/api";
import { CODEC_CHOICES } from "../lib/codec";
import { ENHANCE_LEVELS, type EnhanceLevel } from "../lib/enhance";
import { SCROLL_STYLES, type ScrollStyle } from "../lib/scroll-style";
import {
  SESSION_DEFAULTS,
  overridesForCloud,
  parseSessionOverrides,
  resolveSession,
  type SessionDefaults,
} from "../lib/session-defaults";
import { TOOLBAR_EDGES, type ToolbarEdge } from "../lib/toolbar";
import {
  isDesktopCustomAvailable,
  phase2Api,
  type CloudDevice,
  type QualityPrefsPatch,
  type SavedDeviceSessionPref,
} from "./phase2-api";

export interface HydratedAccountPrefs {
  sessionDefaults?: SessionDefaults;
  enhance?: EnhanceLevel;
  defaultQuality?: QualitySettings;
  localCursor?: boolean;
  softwareCursor?: boolean;
  scrollStyle?: ScrollStyle;
  toolbarEdge?: ToolbarEdge;
  route?: RoutePolicy;
  devicePrefs?: Record<string, SavedDeviceSessionPref>;
  signedIn?: boolean;
}

type HydrateCallback = (data: HydratedAccountPrefs) => void;

let hydrateHandler: HydrateCallback | null = null;
let signedInCache = false;
let cloudDevicesByHostKey = new Map<string, CloudDevice>();
let cloudDevicesByCode = new Map<string, CloudDevice>();

let pendingPrefTimer: number | undefined;
let pendingDesktopPatch: Record<string, unknown> = {};
let pendingSharedPatch: Record<string, unknown> = {};

const pendingDeviceTimers = new Map<string, number>();
const pendingDevicePatches = new Map<string, Record<string, unknown>>();

export function registerHydrateHandler(fn: HydrateCallback) {
  hydrateHandler = fn;
}

export function isAccountSignedInForSync(): boolean {
  return signedInCache;
}

export function setAccountSignedInForSync(signedIn: boolean) {
  signedInCache = signedIn;
  if (!signedIn) {
    cloudDevicesByHostKey.clear();
    cloudDevicesByCode.clear();
  }
}

function asObj(v: unknown): Record<string, unknown> | null {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
}

function parseQuality(raw: unknown): QualitySettings | undefined {
  const o = asObj(raw);
  if (!o) return undefined;
  const fps = typeof o.fps === "number" && o.fps >= 1 && o.fps <= 240 ? o.fps : null;
  const bitrateKbps =
    typeof o.bitrateKbps === "number" && o.bitrateKbps >= 500 && o.bitrateKbps <= 100000
      ? o.bitrateKbps
      : null;
  const maxShort =
    typeof o.maxShort === "number" && o.maxShort >= 0 && o.maxShort <= 8192 ? o.maxShort : null;
  const adaptive = typeof o.adaptive === "boolean" ? o.adaptive : null;
  const codec = CODEC_CHOICES.find((c) => c === o.codec) ?? null;
  if (fps === null || bitrateKbps === null || maxShort === null || adaptive === null || codec === null) {
    return undefined;
  }
  return { fps, bitrateKbps, maxShort, adaptive, codec };
}

function parseVirtualDisplay(raw: unknown): VirtualDisplaySettings | undefined {
  const o = asObj(raw);
  if (!o) return undefined;
  const width = typeof o.width === "number" && o.width >= 0 && o.width <= 8192 ? o.width : null;
  const height = typeof o.height === "number" && o.height >= 0 && o.height <= 8192 ? o.height : null;
  const scale = typeof o.scale === "number" && o.scale >= 0 && o.scale <= 400 ? o.scale : 0;
  const follow = typeof o.follow === "boolean" ? o.follow : false;
  if (width === null || height === null) return undefined;
  return { width, height, scale, follow };
}

function parseDeviceDesktopSlot(config: unknown): SavedDeviceSessionPref | null {
  const root = asObj(config);
  if (!root) return null;
  const slot = asObj(root.desktop);
  if (!slot) return null;
  const pref: SavedDeviceSessionPref = {};
  const q = parseQuality(slot.quality);
  if (q) pref.quality = q;
  const vd = parseVirtualDisplay(slot.virtualDisplay);
  if (vd) pref.virtualDisplay = vd;
  if (typeof slot.audio === "boolean") pref.audio = slot.audio;
  if (typeof slot.hostMute === "boolean") pref.hostMute = slot.hostMute;
  if (typeof slot.privacy === "boolean") pref.privacy = slot.privacy;
  const session = parseSessionOverrides(slot.session);
  if (session) pref.session = session;
  return Object.keys(pref).length > 0 ? pref : null;
}

export function devicePrefKey(hostKey?: string | null, code?: string | null): string | null {
  const hk = hostKey?.trim().toLowerCase();
  if (hk && hk.length === 64) return `hk:${hk}`;
  const c = code?.replace(/\s/g, "");
  if (c && /^\d{6}$/.test(c)) return `code:${c}`;
  return null;
}

export function ingestCloudDevices(list: CloudDevice[]): Record<string, SavedDeviceSessionPref> {
  cloudDevicesByHostKey = new Map();
  cloudDevicesByCode = new Map();
  const extracted: Record<string, SavedDeviceSessionPref> = {};
  for (const d of list) {
    const hk = d.hostKey?.trim().toLowerCase();
    if (hk) cloudDevicesByHostKey.set(hk, d);
    if (d.controlCode) cloudDevicesByCode.set(d.controlCode, d);
    const slot = parseDeviceDesktopSlot(d.config);
    if (slot) {
      if (hk) extracted[`hk:${hk}`] = slot;
      // 控制码在别的服务器上可能是另一台设备，有公钥就不按码记
      else if (d.controlCode) extracted[`code:${d.controlCode}`] = slot;
    }
  }
  if (Object.keys(extracted).length > 0) {
    hydrateHandler?.({ devicePrefs: extracted });
    if (isDesktopCustomAvailable()) {
      void phase2Api.qualityPrefsSave({ devicePrefs: extracted }).catch(() => {});
    }
  }
  return extracted;
}

/**
 * Pull account-level preferences & per-device configs from `account-server` and hydrate store + local disk.
 * Safe to call on app boot and immediately after login.
 */
export async function pullAccountPreferencesAndHydrate(): Promise<void> {
  if (!isDesktopCustomAvailable()) return;
  try {
    const st = await phase2Api.accountStatus();
    signedInCache = st.signedIn;
    if (!st.signedIn) {
      hydrateHandler?.({ signedIn: false });
      return;
    }
    const [prefsReply, devices] = await Promise.all([
      phase2Api.accountPreferencesGet().catch(() => null),
      phase2Api.accountDevices().catch(() => [] as CloudDevice[]),
    ]);
    const devicePrefs = ingestCloudDevices(devices);
    const hydrated: HydratedAccountPrefs = { signedIn: true, devicePrefs };
    const diskPatch: QualityPrefsPatch = {
      devicePrefs: Object.keys(devicePrefs).length > 0 ? devicePrefs : undefined,
    };

    const root = asObj(prefsReply?.preferences);
    const shared = asObj(root?.shared);
    const desktop = asObj(root?.desktop);

    const enhance = ENHANCE_LEVELS.find((l) => l === desktop?.enhance);
    if (enhance) {
      hydrated.enhance = enhance;
      diskPatch.enhance = enhance;
    }
    const dq = parseQuality(desktop?.defaultQuality) ?? parseQuality(shared?.defaultQuality);
    if (dq) {
      hydrated.defaultQuality = dq;
      diskPatch.defaultQuality = dq;
    }
    if (typeof desktop?.localCursor === "boolean") {
      hydrated.localCursor = desktop.localCursor;
      diskPatch.localCursor = desktop.localCursor;
    }
    if (typeof desktop?.softwareCursor === "boolean") {
      hydrated.softwareCursor = desktop.softwareCursor;
    }
    const scrollStyle = SCROLL_STYLES.find((m) => m === desktop?.scrollStyle);
    if (scrollStyle) {
      hydrated.scrollStyle = scrollStyle;
      diskPatch.scrollStyle = scrollStyle;
    }
    const toolbarEdge = TOOLBAR_EDGES.find((e) => e === desktop?.toolbarEdge);
    if (toolbarEdge) {
      hydrated.toolbarEdge = toolbarEdge;
      diskPatch.toolbarEdge = toolbarEdge;
    }
    if (asObj(desktop?.sessionDefaults)) {
      const sessionDefaults = resolveSession(SESSION_DEFAULTS, desktop?.sessionDefaults);
      hydrated.sessionDefaults = sessionDefaults;
      diskPatch.sessionDefaults = sessionDefaults;
    }
    const routeRaw = desktop?.route ?? shared?.route;
    if (routeRaw === "auto" || routeRaw === "preferDirect" || routeRaw === "relayOnly") {
      hydrated.route = routeRaw;
      diskPatch.route = routeRaw;
    }

    hydrateHandler?.(hydrated);
    void phase2Api.qualityPrefsSave(diskPatch).catch(() => {});
  } catch {
    // Offline or older account-server: keep local disk prefs seamlessly.
  }
}

/** Save desktop controller preference to local disk immediately and debounce-sync to cloud account. */
export function persistControllerPref(
  diskPatch: QualityPrefsPatch,
  desktopCloudPatch?: Record<string, unknown>,
  sharedCloudPatch?: Record<string, unknown>,
) {
  if (!isDesktopCustomAvailable()) return;
  void phase2Api.qualityPrefsSave(diskPatch).catch(() => {});
  if (!signedInCache) return;
  if (desktopCloudPatch) Object.assign(pendingDesktopPatch, desktopCloudPatch);
  if (sharedCloudPatch) Object.assign(pendingSharedPatch, sharedCloudPatch);
  if (Object.keys(pendingDesktopPatch).length === 0 && Object.keys(pendingSharedPatch).length === 0) {
    return;
  }
  window.clearTimeout(pendingPrefTimer);
  pendingPrefTimer = window.setTimeout(() => {
    const payload: Record<string, unknown> = {};
    if (Object.keys(pendingDesktopPatch).length > 0) {
      payload.desktop = { ...pendingDesktopPatch };
      pendingDesktopPatch = {};
    }
    if (Object.keys(pendingSharedPatch).length > 0) {
      payload.shared = { ...pendingSharedPatch };
      pendingSharedPatch = {};
    }
    if (Object.keys(payload).length > 0) {
      void phase2Api.accountPreferencesSave(payload).catch(() => {});
    }
  }, 600);
}

/** Persist per-device desktop session preferences (quality, resolution, audio, hostMute, privacy) locally & to cloud. */
export function persistDeviceSessionPref(
  hostKey: string | null | undefined,
  code: string | null | undefined,
  patch: SavedDeviceSessionPref,
) {
  if (!isDesktopCustomAvailable()) return;
  const hk = hostKey?.trim().toLowerCase();
  const c = code?.replace(/\s/g, "");
  const primaryKey = devicePrefKey(hk, c);
  if (primaryKey) {
    const map: Record<string, SavedDeviceSessionPref> = { [primaryKey]: patch };
    if (c && /^\d{6}$/.test(c)) map[`code:${c}`] = patch;
    void phase2Api.qualityPrefsSave({ devicePrefs: map }).catch(() => {});
  }
  if (!signedInCache) return;
  const cloudDev = (hk ? cloudDevicesByHostKey.get(hk) : c && cloudDevicesByCode.get(c)) || null;
  if (!cloudDev) return;

  const clean: Record<string, unknown> = {};
  if (patch.quality) clean.quality = patch.quality;
  if (patch.virtualDisplay) clean.virtualDisplay = patch.virtualDisplay;
  if (typeof patch.audio === "boolean") clean.audio = patch.audio;
  if (typeof patch.hostMute === "boolean") clean.hostMute = patch.hostMute;
  if (typeof patch.privacy === "boolean") clean.privacy = patch.privacy;
  if (patch.session) clean.session = overridesForCloud(patch.session);
  if (Object.keys(clean).length === 0) return;

  const prev = pendingDevicePatches.get(cloudDev.id) ?? {};
  pendingDevicePatches.set(cloudDev.id, { ...prev, ...clean });
  const oldTimer = pendingDeviceTimers.get(cloudDev.id);
  if (oldTimer) window.clearTimeout(oldTimer);
  const timer = window.setTimeout(() => {
    pendingDeviceTimers.delete(cloudDev.id);
    const slot = pendingDevicePatches.get(cloudDev.id);
    pendingDevicePatches.delete(cloudDev.id);
    if (!slot) return;
    void phase2Api.accountPatchDevice(cloudDev.id, null, null, { desktop: slot }).catch(() => {});
  }, 650);
  pendingDeviceTimers.set(cloudDev.id, timer);
}
