// 全局状态：标签（主页 / 多屏总览 / 会话）、设置页、我的设备、本机（被控端）、服务器状态等。
// 桌面版的"我的设备"和软件光标保存在 config.toml 里，悬浮条偏好按登录用户保存；画面增强、本地光标、滚屏方式
// 和对方无关，存在 WebView / 浏览器的 localStorage 里；其余只在控制台打开期间有效。
import { useCallback, useSyncExternalStore } from "react";
import { api } from "./api";
import { decoderSupport } from "./codec";
import type { AppInfo, Codec, HostState, Problem, QualitySettings, Relay, RoutePolicy, SavedDevice, ServerConfig, ServerState, SessionLink, UpdateStatus } from "./api";
import { CODEC_CHOICES, bestCodec } from "./codec";
import type { ExtensionChoice, ResolutionDraft } from "./connection-form";
import { fmtCode, sameDevice } from "./devices";
import { LAN } from "./lan";
import { ENHANCE_LEVELS, type EnhanceLevel } from "./enhance";
import { OS } from "./platform";
import { SCROLL_STYLES, type ScrollStyle } from "./scroll-style";
import { DEFAULT_PRESET, presetSettings, type PresetId } from "./presets";
import type { DesktopMode, RemoteSession } from "./session";
import { SESSION_DEFAULTS, resolveSession, type SessionDefaults, type SessionOverrides } from "./session-defaults";
import type { TerminalSession } from "./terminal";
import { TOOLBAR_EDGES, type ToolbarEdge, type ToolbarPreferences } from "./toolbar";

export interface SavedVirtualDisplayPref {
  width: number;
  height: number;
  scale: number;
  follow: boolean;
}

export interface SavedDeviceSessionPref {
  quality?: {
    fps: number;
    bitrateKbps: number;
    maxShort: number;
    adaptive: boolean;
    codec: string;
  } | null;
  virtualDisplay?: SavedVirtualDisplayPref | null;
  audio?: boolean | null;
  hostMute?: boolean | null;
  privacy?: boolean | null;
  /** 对会话默认值的覆盖，整组替换 */
  session?: SessionOverrides | null;
}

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

type PrefPersistHook = (
  diskPatch: Record<string, unknown>,
  desktopCloudPatch?: Record<string, unknown>,
  sharedCloudPatch?: Record<string, unknown>,
) => void;

let prefPersistHook: PrefPersistHook | null = null;

export function setPrefPersistHook(hook: PrefPersistHook | null) {
  prefPersistHook = hook;
}

function normalizeDevicePrefKey(hostKey?: string | null, code?: string | null): string | null {
  const hk = hostKey?.trim().toLowerCase();
  if (hk && hk.length === 64) return `hk:${hk}`;
  const c = code?.replace(/\s/g, "");
  if (c && /^\d{6}$/.test(c)) return `code:${c}`;
  return null;
}

/** 一个标签里的连接：桌面（画面）或者终端（见 terminal.ts） */
export type Session = RemoteSession | TerminalSession;

/** 桌面会话（多屏总览、弹出窗口、画面的设置只管它们） */
export const isDesktop = (s: Session): s is RemoteSession => s.kind === "desktop";

/** "home" = 主页（本机 + 连接 + 我的设备），"grid" = 多屏总览，"settings" = 设置，其余为会话 id */
export type View = "home" | "grid" | "settings" | string;

/** 设置页的各部分 */
export type SettingsSection = "general" | "host" | "server" | "updates" | "about";

/** 主页上"连接"里正在输入的内容（切到别的标签再回来时还在） */
export interface Draft {
  code: string;
  preset: PresetId;
  /** 只与当前控制码关联，不写入设备记录。 */
  pairing: string;
  /** 当前选择的连接方式。 */
  mode: DesktopMode | "terminal";
  resolution: ResolutionDraft;
  resolutionError: boolean;
  busy: boolean;
  /** 保存类型而不是文字：切换语言后错误提示也跟着变 */
  error: Problem | null;
}

/** 本次关闭的会话（Ctrl+Shift+T 重新打开最近关闭的一个）。终端没有画质（settings 为 null） */
export interface Recent {
  server: string;
  code: string;
  name: string;
  settings: QualitySettings | null;
  mode: Draft["mode"];
  extension?: ExtensionChoice;
}

const sessionMode = (s: Session): Draft["mode"] =>
  s.kind === "terminal" ? "terminal" : s.mode;

/**
 * 等用户确认的操作：关闭窗口会断开所有会话；更换控制码、忘掉配对过的设备、退出 Airhand 都收不回来
 */
export type Confirm =
  | null
  | { kind: "close"; sessions: number }
  | { kind: "newCode" }
  | { kind: "forgetPaired"; n: number; lan?: boolean }
  /** 局域网共享（n 是端口）：打开；关掉、换端口会断开正在用的连接 */
  | { kind: "lanOn" | "lanOff" | "lanPort"; n: number; apply: () => void }
  /** 在 Windows 防火墙里为一个网络放行 */
  | { kind: "lanAllow"; network: string; subnet: string; address: string; apply: () => void }
  | { kind: "endTerminal"; n: number; session?: TerminalSession }
  | { kind: "quit" };

export interface RelayState extends Relay {
  link: SessionLink | null;
  status: ServerState;
  /** 在自动重试的 connecting 阶段仍保留上一次错误。 */
  problem: Problem | null;
  dispose?: () => void;
}

function idleRelay(r: Relay): RelayState {
  return { ...r, link: null, status: { state: "connecting" }, problem: null };
}

interface State {
  /** 顺序就是标签的顺序（桌面和终端都在里面） */
  sessions: Session[];
  view: View;
  /** 控制台最小化或网页隐藏，只影响视频，不改变选中的标签。 */
  consoleHidden: boolean;
  /** 从哪里打开的设置（关掉设置时回去） */
  settingsFrom: View;
  settingsSection: SettingsSection;
  /** 主页上的连接 */
  draft: Draft;
  /** 每次要求把键盘放到主页的控制码输入框时加一（Ctrl+T、点 +） */
  homeFocus: number;
  recent: Recent[];
  /** 我的设备：连接过的电脑，最近连过的在前面 */
  devices: SavedDevice[];
  /** 我的设备能不能保存（桌面版：config.toml）；网页版只在本页面的内存里 */
  devicesSaved: boolean;
  confirm: Confirm;
  /** 第一项是主服务器；桌面版的最后一项是局域网直连（LAN）。选择只影响主页，不改变任何已打开的会话。 */
  servers: RelayState[];
  selectedServer: string;
  savingServers: boolean;
  app: AppInfo | null;
  /** 本机的被控端（桌面版）；网页版、还没读到时为 null */
  host: HostState | null;
  /** 自动更新（桌面版）；网页版、还没读到时为 null */
  update: UpdateStatus | null;
  decoders: Codec[];
  webDecoders: Codec[];
  nativeDecoders: Codec[];
  immersive: boolean;
  toolbar: ToolbarPreferences;
  toolbarSaveFailed: boolean;
  /** 发起会话和重连时读取；修改设置不会打断当前连接。 */
  route: RoutePolicy;
  /** 画面增强（所有会话通用，见 enhance.ts） */
  enhance: EnhanceLevel;
  /** 上次调整过的默认画质（用于首次连接新设备或通过控制码连接时沿用全部画质选项） */
  defaultQuality: QualitySettings | null;
  /**
   * 对方把光标画进了画面里时（拖动、缩放窗口等）也显示本机的光标：跟手，只是和画面里的那个一起有两个。
   * 关掉时只看画面里的。所有会话通用，默认打开（见 session.ts 的 applyCursor）
   */
  localCursor: boolean;
  /** Windows 桌面版默认只在窗口全屏时绘制；旧配置中的显式选择优先。 */
  softwareCursor: boolean | "fullscreen";
  /** 滚屏方式（所有会话通用，见 scroll-style.ts） */
  scrollStyle: ScrollStyle;
  /** 按设备记住的会话偏好（画质、被控端分辨率、声音、静音、防窥），来自本地磁盘与云账号同步 */
  devicePrefs: Record<string, SavedDeviceSessionPref>;
  /** 新会话的默认值，设备可以逐项覆盖 */
  sessionDefaults: SessionDefaults;
  /** 当前是否已登录云账号（用于在面板上展示“已同步至账号”标识） */
  accountSignedIn: boolean;
}

const MAX_RECENT = 8;
const ENHANCE_KEY = "airhand.enhance";
const DEFAULT_QUALITY_KEY = "airhand.defaultQuality";
const LOCAL_CURSOR_KEY = "airhand.localCursor";
const SOFTWARE_CURSOR_KEY = "airhand.softwareCursor";
const SCROLL_STYLE_KEY = "airhand.scrollStyle";
const TOOLBAR_EDGE_KEY = "airhand.toolbarEdge";
const TOOLBAR_PINNED_KEY = "airhand.toolbarPinned";
const ROUTE_KEY = "airhand.route";
const SESSION_DEFAULTS_KEY = "airhand.sessionDefaults";

type InjectedQualityPrefs = {
  enhance?: string | null;
  defaultQuality?: Partial<QualitySettings> | null;
  localCursor?: boolean | null;
  scrollStyle?: string | null;
  toolbarEdge?: string | null;
  route?: string | null;
  sessionDefaults?: unknown;
  devicePrefs?: Record<string, SavedDeviceSessionPref> | null;
};

function injectedQualityPrefs(): InjectedQualityPrefs | undefined {
  return (globalThis as { __AIRHAND_QUALITY_PREFS__?: InjectedQualityPrefs }).__AIRHAND_QUALITY_PREFS__;
}

function loadRoute(): RoutePolicy {
  const injected = injectedQualityPrefs()?.route;
  if (injected === "preferDirect" || injected === "relayOnly" || injected === "auto") return injected;
  try {
    const v = globalThis.localStorage?.getItem(ROUTE_KEY);
    return v === "preferDirect" || v === "relayOnly" ? v : "auto";
  } catch {
    return "auto";
  }
}

function loadSessionDefaults(): SessionDefaults {
  const injected = injectedQualityPrefs()?.sessionDefaults;
  if (injected) return resolveSession(SESSION_DEFAULTS, injected);
  try {
    return resolveSession(SESSION_DEFAULTS, JSON.parse(globalThis.localStorage?.getItem(SESSION_DEFAULTS_KEY) ?? "null"));
  } catch {
    return SESSION_DEFAULTS;
  }
}

function loadDevicePrefs(): Record<string, SavedDeviceSessionPref> {
  const injected = injectedQualityPrefs()?.devicePrefs;
  if (injected && typeof injected === "object") {
    return { ...injected };
  }
  return {};
}

function sanitizeQuality(
  raw: { fps?: unknown; bitrateKbps?: unknown; maxShort?: unknown; adaptive?: unknown; codec?: unknown } | null | undefined,
): QualitySettings | null {
  if (!raw || typeof raw !== "object") return null;
  const fps = typeof raw.fps === "number" && raw.fps >= 1 && raw.fps <= 240 ? raw.fps : null;
  const bitrateKbps =
    typeof raw.bitrateKbps === "number" && raw.bitrateKbps >= 500 && raw.bitrateKbps <= 100000
      ? raw.bitrateKbps
      : null;
  const maxShort =
    typeof raw.maxShort === "number" && raw.maxShort >= 0 && raw.maxShort <= 8192 ? raw.maxShort : null;
  const adaptive = typeof raw.adaptive === "boolean" ? raw.adaptive : null;
  const codec = CODEC_CHOICES.find((c) => c === raw.codec) ?? null;
  if (fps === null || bitrateKbps === null || maxShort === null || adaptive === null || codec === null) {
    return null;
  }
  return { fps, bitrateKbps, maxShort, adaptive, codec };
}

/** 上次选的画面增强（桌面版优先读 Rust 持久化注入，读不到回退 localStorage） */
export function loadEnhance(): EnhanceLevel {
  const injected = injectedQualityPrefs()?.enhance;
  if (injected) {
    const hit = ENHANCE_LEVELS.find((l) => l === injected);
    if (hit) return hit;
  }
  try {
    const v = globalThis.localStorage?.getItem(ENHANCE_KEY);
    return ENHANCE_LEVELS.find((l) => l === v) ?? "off";
  } catch {
    return "off";
  }
}

export function loadDefaultQuality(): QualitySettings | null {
  const injected = sanitizeQuality(injectedQualityPrefs()?.defaultQuality);
  if (injected) return injected;
  try {
    const raw = globalThis.localStorage?.getItem(DEFAULT_QUALITY_KEY);
    if (!raw) return null;
    return sanitizeQuality(JSON.parse(raw) as Partial<QualitySettings>);
  } catch {
    return null;
  }
}

/** 控制码只在一台服务器里唯一。按码记的偏好只属于主服务器，别的服务器只认设备公钥。 */
export const prefCode = (server: string, code: string) => (server === state.servers[0]?.server ? code : null);

/** 查找某台设备记住的桌面会话偏好（优先按 hostKey，再按控制码） */
export function lookupDevicePref(
  hostKey?: string | null,
  code?: string | null,
): SavedDeviceSessionPref | null {
  const hk = hostKey?.trim().toLowerCase();
  if (hk && hk.length === 64 && state.devicePrefs[`hk:${hk}`]) {
    return state.devicePrefs[`hk:${hk}`];
  }
  const c = code?.replace(/\s/g, "");
  if (c && /^\d{6}$/.test(c) && state.devicePrefs[`code:${c}`]) {
    return state.devicePrefs[`code:${c}`];
  }
  return null;
}

/** 选出连接设备时应使用的画质：优先云账号/本机按设备记住的画质，其次设备记录画质、全局默认画质，最后才是预设 */
export function resolveInitialQuality(
  existing: QualitySettings | null | undefined,
  preset: PresetId,
  decoders: Codec[],
  hostKey?: string | null,
  code?: string | null,
): QualitySettings {
  const prefQ = sanitizeQuality(lookupDevicePref(hostKey, code)?.quality);
  const base = prefQ ?? existing ?? state.defaultQuality;
  const fallback: Codec = bestCodec(decoders) ?? "h264";
  if (base) {
    const codec = decoders.includes(base.codec) ? base.codec : fallback;
    return { ...base, codec };
  }
  return presetSettings(preset, fallback);
}

/** 本地光标的设置（桌面版优先读磁盘注入，读不到就是打开） */
export function loadLocalCursor(): boolean {
  const injected = injectedQualityPrefs()?.localCursor;
  if (typeof injected === "boolean") return injected;
  try {
    return globalThis.localStorage?.getItem(LOCAL_CURSOR_KEY) !== "0";
  } catch {
    return true;
  }
}

/** 桌面版的 WebView 是临时的，和外观一样从配置文件注入；网页版才读浏览器存储。 */
const injected = globalThis as {
  __AIRHAND_SOFTWARE_CURSOR__?: boolean | null;
  __AIRHAND_TOOLBAR__?: ToolbarPreferences;
  __AIRHAND_METAL_CODECS__?: unknown;
};

function loadToggle(key: string, saved: boolean | undefined, fallback: boolean): boolean {
  if (typeof saved === "boolean") return saved;
  try {
    const v = globalThis.localStorage?.getItem(key);
    if (v === "1") return true;
    if (v === "0") return false;
  } catch {
    // 浏览器禁用了本地存储。
  }
  return fallback;
}

function loadToolbar(): ToolbarPreferences {
  const saved = api.kind === "desktop" ? injected.__AIRHAND_TOOLBAR__ : undefined;
  let edge: string | null | undefined = saved?.edge ?? injectedQualityPrefs()?.toolbarEdge;
  try {
    edge ??= globalThis.localStorage?.getItem(TOOLBAR_EDGE_KEY);
  } catch {
    // 浏览器禁用了本地存储。
  }
  return {
    edge: TOOLBAR_EDGES.find((e) => e === edge) ?? "top",
    pinned: loadToggle(TOOLBAR_PINNED_KEY, saved?.pinned, false),
  };
}

/** 滚屏方式的设置（桌面版优先读磁盘注入，读不到就是自动滚动） */
export function loadScrollStyle(): ScrollStyle {
  const injected = injectedQualityPrefs()?.scrollStyle;
  const hit = SCROLL_STYLES.find((m) => m === injected);
  if (hit) return hit;
  try {
    const v = globalThis.localStorage?.getItem(SCROLL_STYLE_KEY);
    return SCROLL_STYLES.find((m) => m === v) ?? "auto";
  } catch {
    return "auto";
  }
}

/** 记下这台电脑的显示偏好 */
function saveLocal(key: string, value: string): boolean {
  try {
    if (!globalThis.localStorage) return false;
    globalThis.localStorage.setItem(key, value);
    return true;
  } catch {
    // 存不了（例如浏览器禁用了存储）：只在这次有效
    return false;
  }
}

export const emptyDraft = (): Draft => ({
  code: "",
  preset: DEFAULT_PRESET,
  pairing: "",
  mode: "desktop",
  resolution: { local: true, width: "", height: "" },
  resolutionError: false,
  busy: false,
  error: null,
});

let state: State = {
  sessions: [],
  view: "home",
  consoleHidden: false,
  settingsFrom: "home",
  settingsSection: "general",
  draft: emptyDraft(),
  homeFocus: 0,
  recent: [],
  devices: [],
  devicesSaved: false,
  confirm: null,
  servers: [{ ...idleRelay({ server: "", name: "", fingerprint: "" }), link: api }],
  selectedServer: "",
  savingServers: false,
  app: null,
  host: null,
  update: null,
  ...decoderSupport([], api.kind === "desktop" ? injected.__AIRHAND_METAL_CODECS__ : undefined),
  immersive: false,
  toolbar: loadToolbar(),
  toolbarSaveFailed: false,
  route: loadRoute(),
  enhance: loadEnhance(),
  defaultQuality: loadDefaultQuality(),
  localCursor: loadLocalCursor(),
  softwareCursor: api.kind === "desktop"
    ? injected.__AIRHAND_SOFTWARE_CURSOR__ ?? (OS === "win" ? "fullscreen" : false)
    : loadToggle(SOFTWARE_CURSOR_KEY, undefined, false),
  scrollStyle: loadScrollStyle(),
  devicePrefs: loadDevicePrefs(),
  sessionDefaults: loadSessionDefaults(),
  accountSignedIn: false,
};

const listeners = new Set<() => void>();

function set(patch: Partial<State>) {
  state = { ...state, ...patch };
  syncVisibility();
  for (const l of listeners) l();
}

/** 视频还要看窗口是否隐藏；声音、麦克风和手柄归属只跟随标签。 */
function syncVisibility() {
  for (const s of state.sessions) {
    if (isDesktop(s)) s.setVisible(state.view === "grid" || state.view === s.id, state.consoleHidden);
    s.setForeground(state.view === s.id);
  }
}

/** 多屏总览标签：两台以上（桌面会话，终端不在总览里）才有意义；正在看的时候不消失 */
export const showGrid = (st: State) => {
  const n = st.sessions.filter(isDesktop).length;
  return n >= 2 || (st.view === "grid" && n > 0);
};

/**
 * 给用户看的服务器状态：连不上之后在重试的，连上之前都算离线（不在「离线」和「连接中」之间来回跳）；
 * 只有第一次连接（还没出过问题）时是连接中
 */
export type ServerStatus = "connected" | "connecting" | "offline";
export const serverStatus = (r: RelayState): ServerStatus =>
  r.status.state === "connected" ? "connected" : r.problem ? "offline" : "connecting";

export const selectedRelay = (st: State) => st.servers.find((r) => r.server === st.selectedServer)!;

/** 配置了不止一台中转服务器：要写明是哪一台 */
export const multiRelay = (st: State) => st.servers.filter((r) => r.server !== LAN).length > 1;

/** 标签栏显示当前会话的服务器；主页显示下一次连接选择的服务器。 */
export function visibleRelay(st: State) {
  const server = st.sessions.find((s) => s.id === st.view)?.server;
  return st.servers.find((r) => r.server === server) ?? selectedRelay(st);
}

/** 每条连接独立订阅，不能让另一台服务器的同码上线通知触发重试。 */
export function observeServer(link: SessionLink) {
  const update = (status: ServerState) => {
    const old = state.servers.find((r) => r.link === link);
    if (!old) return;
    const problem = status.state === "disconnected" ? status.reason : status.state === "connected" ? null : old.problem;
    set({ servers: state.servers.map((r) => r === old ? { ...r, status, problem } : r) });
    if (status.state === "connected" && old.status.state !== "connected") {
      for (const s of state.sessions) if (s.server === old.server) s.serverConnected();
    }
  };
  let initial = true;
  void link.serverStatus().then((s) => { if (initial) update(s); });
  const unStatus = link.onServerStatus((s) => { initial = false; update(s); });
  const unOnline = link.onHostOnline((code) => {
    const server = state.servers.find((r) => r.link === link)?.server;
    for (const s of state.sessions) if (s.server === server) s.hostOnline(code);
  });
  return () => { initial = false; unStatus(); unOnline(); };
}

/** 只为主页选中的服务器和还有标签的服务器保留连接。主连接还负责 appInfo，始终保留。 */
function activeLinks(servers: RelayState[], selected: string, sessions: Session[]) {
  return servers.map((r) => {
    if (r.server === selected && !r.link) {
      const link = api.serverSettings!.open(r.server);
      const unlisten = observeServer(link);
      return { ...r, link, dispose: () => { unlisten(); link.dispose(); } };
    }
    if (r.dispose && r.server !== selected && !sessions.some((s) => s.server === r.server)) {
      r.dispose();
      const { name, server, fingerprint, remembered } = r;
      return idleRelay({ name, server, fingerprint, remembered });
    }
    return r;
  });
}

function selection(servers: RelayState[], selectedServer: string) {
  const draft = state.selectedServer && state.selectedServer !== selectedServer
    ? { ...state.draft, code: "", pairing: "", error: null, resolutionError: false }
    : state.draft;
  return { servers: activeLinks(servers, selectedServer, state.sessions), selectedServer, draft };
}

function selectServer(server: string) {
  if (state.draft.busy || state.savingServers || server === state.selectedServer) return;
  if (state.servers.some((r) => r.server === server)) set(selection(state.servers, server));
}

/** 仅地址或固定指纹变了才需要换连接；保存列表、修改名字不影响现有的 Worker。 */
function configureServers(app: AppInfo, cfg?: ServerConfig, select?: string) {
  const [primary, ...previous] = state.servers;
  const server = cfg?.server ?? app.server;
  // 主服务器的状态由原 WebSocket 上的订阅负责。保存命令返回时它可能已经重连。
  const main = { ...primary, server, fingerprint: cfg?.fingerprint ?? "" };
  const extras = (cfg?.relays ?? []).map((r) => {
    const old = previous.find((x) => x.server === r.server && x.fingerprint === r.fingerprint);
    return old ? { ...old, ...r } : idleRelay(r);
  });
  // 局域网直连不是服务器，不在设置里，也不随服务器设置重连
  if (api.kind === "desktop") {
    extras.push(previous.find((x) => x.server === LAN) ?? idleRelay({ server: LAN, name: "", fingerprint: "" }));
  }
  for (const old of previous) {
    if (old.link && !extras.some((x) => x.link === old.link)) old.dispose?.();
  }
  const servers = [main, ...extras];
  const wanted = select ?? state.selectedServer;
  const next = servers.some((r) => r.server === wanted) ? wanted : server;
  set({
    app: cfg ? { ...app, server, pinned: !!cfg.fingerprint } : app,
    ...selection(servers, next),
    recent: state.recent.filter((entry) => servers.some((r) => r.server === entry.server)),
  });
}

/** 标签栏从左到右的顺序（设置不是标签） */
export function tabOrder(st: State = state): View[] {
  return ["home", ...(showGrid(st) ? ["grid"] : []), ...st.sessions.map((s) => s.id)];
}

/** 有几个控制端正在控制本机（标题栏、主页上提示） */
export const controlledBy = (st: State) =>
  st.host?.available && st.host.runtime === "running" ? st.host.controllers.length : 0;

export const store = {
  get: () => state,
  subscribe: (fn: () => void) => {
    listeners.add(fn);
    return () => listeners.delete(fn);
  },
  configureServers,
  selectServer,
  setSavingServers: (savingServers: boolean) => set({ savingServers }),
  setHost: (host: HostState) => set({ host }),
  setUpdate: (update: UpdateStatus) => set({ update }),
  setWebDecoders: (web: Codec[]) => set(decoderSupport(web, state.nativeDecoders)),
  setConsoleHidden: (consoleHidden: boolean) => {
    if (consoleHidden !== state.consoleHidden) set({ consoleHidden });
  },
  setView: (view: View) => {
    if (view === "settings") return store.openSettings();
    const isSession = state.sessions.some((s) => s.id === view);
    set({ view: isSession || view === "grid" ? view : "home", immersive: isSession ? state.immersive : false });
  },
  setImmersive: (immersive: boolean) => {
    set({ immersive });
    // 在请求窗口全屏前切换指针，不能等 resize 或下一包远端光标。
    const active = state.sessions.find((s) => s.id === state.view);
    if (active && isDesktop(active)) active.refreshCursor();
  },
  setRoute: (route: RoutePolicy) => {
    saveLocal(ROUTE_KEY, route);
    set({ route });
    prefPersistHook?.({ route }, { route }, { route });
  },
  setToolbar: async (change: Partial<ToolbarPreferences>) => {
    const toolbar = { ...state.toolbar, ...change };
    if (toolbar.edge === state.toolbar.edge && toolbar.pinned === state.toolbar.pinned) return;
    set({ toolbar, toolbarSaveFailed: false });
    prefPersistHook?.({ toolbarEdge: toolbar.edge }, { toolbarEdge: toolbar.edge });
    const saved = api.saveToolbar
      ? await api.saveToolbar(toolbar).then(() => true, () => false)
      : saveLocal(TOOLBAR_EDGE_KEY, toolbar.edge) && saveLocal(TOOLBAR_PINNED_KEY, toolbar.pinned ? "1" : "0");
    if (!saved && state.toolbar === toolbar) set({ toolbarSaveFailed: true });
  },
  /** 画面增强：记下来，所有会话马上按它重画 */
  setEnhance: (enhance: EnhanceLevel) => {
    if (enhance === state.enhance) return;
    saveLocal(ENHANCE_KEY, enhance);
    set({ enhance });
    prefPersistHook?.({ enhance }, { enhance });
    for (const s of state.sessions.filter(isDesktop)) s.refreshLayout();
  },
  setDefaultQuality: (defaultQuality: QualitySettings) => {
    const clean: QualitySettings = {
      fps: defaultQuality.fps,
      bitrateKbps: defaultQuality.bitrateKbps,
      maxShort: defaultQuality.maxShort,
      adaptive: defaultQuality.adaptive,
      codec: defaultQuality.codec,
    };
    saveLocal(DEFAULT_QUALITY_KEY, JSON.stringify(clean));
    set({ defaultQuality: clean });
    prefPersistHook?.({ defaultQuality: clean }, { defaultQuality: clean }, { defaultQuality: clean });
  },
  /** 画面里有光标时显不显示本机的光标：记下来，所有会话马上换指针 */
  setLocalCursor: (localCursor: boolean) => {
    if (localCursor === state.localCursor) return;
    saveLocal(LOCAL_CURSOR_KEY, localCursor ? "1" : "0");
    set({ localCursor });
    prefPersistHook?.({ localCursor }, { localCursor });
    for (const s of state.sessions.filter(isDesktop)) s.refreshCursor();
  },
  /** 滚屏方式：记下来，下一次移动指针时生效 */
  setScrollStyle: (scrollStyle: ScrollStyle) => {
    if (scrollStyle === state.scrollStyle) return;
    saveLocal(SCROLL_STYLE_KEY, scrollStyle);
    set({ scrollStyle });
    prefPersistHook?.({ scrollStyle }, { scrollStyle });
  },
  setSessionDefaults: (patch: Partial<SessionDefaults>) => {
    const sessionDefaults = { ...state.sessionDefaults, ...patch };
    saveLocal(SESSION_DEFAULTS_KEY, JSON.stringify(sessionDefaults));
    set({ sessionDefaults });
    prefPersistHook?.({ sessionDefaults }, { sessionDefaults });
  },
  patchDevicePrefLocal: (hostKey: string | null | undefined, code: string | null | undefined, patch: SavedDeviceSessionPref) => {
    const next = { ...state.devicePrefs };
    const k = normalizeDevicePrefKey(hostKey, code);
    if (k) next[k] = { ...next[k], ...patch };
    const c = code?.replace(/\s/g, "");
    if (c && /^\d{6}$/.test(c)) next[`code:${c}`] = { ...next[`code:${c}`], ...patch };
    set({ devicePrefs: next });
  },
  applyHydratedAccountPrefs: (data: HydratedAccountPrefs) => {
    const patch: Partial<State> = {};
    if (typeof data.signedIn === "boolean") patch.accountSignedIn = data.signedIn;
    if (data.enhance && data.enhance !== state.enhance) {
      saveLocal(ENHANCE_KEY, data.enhance);
      patch.enhance = data.enhance;
    }
    if (data.defaultQuality) {
      saveLocal(DEFAULT_QUALITY_KEY, JSON.stringify(data.defaultQuality));
      patch.defaultQuality = data.defaultQuality;
    }
    if (typeof data.localCursor === "boolean" && data.localCursor !== state.localCursor) {
      saveLocal(LOCAL_CURSOR_KEY, data.localCursor ? "1" : "0");
      patch.localCursor = data.localCursor;
    }
    if (typeof data.softwareCursor === "boolean" && data.softwareCursor !== state.softwareCursor) {
      saveLocal(SOFTWARE_CURSOR_KEY, data.softwareCursor ? "1" : "0");
      patch.softwareCursor = data.softwareCursor;
    }
    if (data.scrollStyle && data.scrollStyle !== state.scrollStyle) {
      saveLocal(SCROLL_STYLE_KEY, data.scrollStyle);
      patch.scrollStyle = data.scrollStyle;
    }
    if (data.toolbarEdge && data.toolbarEdge !== state.toolbar.edge) {
      saveLocal(TOOLBAR_EDGE_KEY, data.toolbarEdge);
      patch.toolbar = { ...state.toolbar, edge: data.toolbarEdge };
    }
    if (data.sessionDefaults) {
      saveLocal(SESSION_DEFAULTS_KEY, JSON.stringify(data.sessionDefaults));
      patch.sessionDefaults = data.sessionDefaults;
    }
    if (data.route && data.route !== state.route) {
      saveLocal(ROUTE_KEY, data.route);
      patch.route = data.route;
    }
    if (data.devicePrefs && Object.keys(data.devicePrefs).length > 0) {
      const merged = { ...state.devicePrefs };
      for (const [k, v] of Object.entries(data.devicePrefs)) {
        merged[k] = { ...merged[k], ...v };
      }
      patch.devicePrefs = merged;
    }
    if (Object.keys(patch).length > 0) {
      set(patch);
      if (patch.enhance) {
        for (const s of state.sessions.filter(isDesktop)) s.refreshLayout();
      }
      if (patch.localCursor !== undefined || patch.softwareCursor !== undefined) {
        for (const s of state.sessions.filter(isDesktop)) s.refreshCursor();
      }
    }
  },

  // ── 标签 ──

  /** 回到主页，键盘放到控制码的输入框里（Ctrl+T、标签栏的 +） */
  goHome: () => set({ view: "home", immersive: false, homeFocus: state.homeFocus + 1 }),
  patchDraft: (patch: Partial<Draft>) => set({ draft: { ...state.draft, ...patch } }),
  /** 打开设置（`section`：直接到那一部分）。再打开一次是关掉 */
  openSettings: (section?: SettingsSection) => {
    if (state.view === "settings" && !section) return store.closeSettings();
    set({
      view: "settings",
      settingsFrom: state.view === "settings" ? state.settingsFrom : state.view,
      settingsSection: section ?? state.settingsSection,
      immersive: false,
    });
  },
  setSettingsSection: (settingsSection: SettingsSection) => set({ settingsSection }),
  /** 关掉设置：回到打开它之前的地方（那个会话已经关了的话回主页） */
  closeSettings: () => {
    if (state.view !== "settings") return;
    const back = state.settingsFrom;
    const ok = back === "grid" ? showGrid(state) : state.sessions.some((s) => s.id === back);
    set({ view: ok ? back : "home" });
  },
  /** 连上了：清空控制码，保留画质。连续打开仅观看会话时不能自动切回控制。 */
  add: (s: Session) =>
    set({
      sessions: [...state.sessions, s],
      view: s.id,
      draft: { ...emptyDraft(), preset: state.draft.preset, resolution: state.draft.resolution,
        mode: isDesktop(s) && (s.initialMode === "viewOnly" || s.extension) ? s.initialMode : "desktop" },
      recent: state.recent.filter((r) => !sameDevice(r, s) || r.mode !== sessionMode(s)),
    }),
  /** 关闭会话标签（断开连接）。和浏览器一样，关掉当前标签后显示右边的，没有就显示左边的 */
  remove: (id: string) => {
    const idx = state.sessions.findIndex((s) => s.id === id);
    if (idx < 0) return;
    const s = state.sessions[idx];
    s.dispose();
    const sessions = state.sessions.filter((x) => x.id !== id);
    const settings = isDesktop(s) ? s.settings : null;
    const mode = sessionMode(s);
    const recent = [
      { server: s.server, code: s.code, name: s.hostName, settings, mode, extension: isDesktop(s) ? s.extension : undefined },
      ...state.recent.filter((r) => !sameDevice(r, s) || r.mode !== mode),
    ].slice(0, MAX_RECENT);
    let { view } = state;
    if (view === id || (view === "grid" && !sessions.some(isDesktop))) {
      view = sessions[idx]?.id ?? sessions[idx - 1]?.id ?? "home";
    }
    const servers = activeLinks(state.servers, state.selectedServer, sessions);
    set({ sessions, servers, view, recent, immersive: view === state.view ? state.immersive : false });
  },
  /** 拖动标签：把会话移到第 `to` 个（只在会话之间排序） */
  move: (id: string, to: number) => {
    const from = state.sessions.findIndex((s) => s.id === id);
    if (from < 0 || from === to || to < 0 || to >= state.sessions.length) return;
    const sessions = [...state.sessions];
    const [s] = sessions.splice(from, 1);
    sessions.splice(to, 0, s);
    set({ sessions });
  },
  /** 切到相邻的标签（循环） */
  cycle: (delta: number) => {
    const tabs = tabOrder();
    const i = tabs.indexOf(state.view);
    store.setView(tabs[(i + delta + tabs.length) % tabs.length]);
  },
  /** Ctrl+1…8 切到第 n 个标签，Ctrl+9 切到最后一个（和浏览器一样） */
  selectTab: (n: number) => {
    const tabs = tabOrder();
    const v = n >= 9 ? tabs[tabs.length - 1] : tabs[n - 1];
    if (v) store.setView(v);
  },
  setDevices: (devices: SavedDevice[], saved = state.devicesSaved) => set({ devices, devicesSaved: saved }),

  setConfirm: (confirm: Confirm) => set({ confirm }),
};

export function useStore<T>(select: (s: State) => T): T {
  return useSyncExternalStore(store.subscribe, () => select(state));
}

/** 会话显示的名字：在我的设备里起过名字就用它，否则用对方的设备名，都没有就是控制码 */
export function useSessionTitle(s: Session): string {
  const alias = useStore((st) => st.devices.find((d) => sameDevice(d, s))?.alias ?? null);
  const name = alias || s.hostName || fmtCode(s.code);
  return s.kind === "terminal" && s.number !== null ? `#${s.number} · ${name}` : name;
}

/** 订阅单个会话的变化 */
export function useSession(s: Session | undefined): number {
  const sub = useCallback(
    (fn: () => void) => {
      if (!s) return () => {};
      const off = s.subscribe(fn);
      return () => void off();
    },
    [s],
  );
  const get = useCallback(() => (s ? s.getVersion() : 0), [s]);
  return useSyncExternalStore(sub, get);
}
