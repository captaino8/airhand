// Phase 2 custom Tauri IPC client wrappers (isolated from upstream api.ts).
// Gracefully degrades when running outside Tauri desktop (e.g., web build or unit tests).
import type { SessionOverrides } from "../lib/session-defaults";
import { invoke } from "@tauri-apps/api/core";
import { api } from "../lib/api";

export interface AccountStatus {
  signedIn: boolean;
  serverUrl: string;
  username: string | null;
  deviceId: string | null;
  trustedControllerCount?: number;
}

export interface CloudDevice {
  id: string;
  hostKey: string;
  relayServer: string;
  controlCode: string;
  name: string;
  alias: string | null;
  groupName: string | null;
  os: string;
  platform: string;
  macAddrs: string[];
  lanAddrs: string[];
  config?: Record<string, unknown> | null;
  locked: boolean;
  online: boolean;
  lastSeenMs: number;
  updatedAt: number;
}

export interface GuestCodeInfo {
  code: string;
  relayServer: string;
  controlCode: string;
  hostKey: string | null;
  pairingCode: string | null;
  label: string | null;
  expiresAt: number;
}

export interface VaultEntryMeta {
  hostKey: string;
  autoUnlock: boolean;
  requireBiometric: boolean;
  updatedAt: number;
}

export interface ReadinessItem {
  id: string;
  ok: boolean;
  detail: string;
}

export interface ReadinessReport {
  platform: string;
  screenLocked: boolean;
  canUnlock: boolean;
  daemonStatus: string;
  macAddrs: string[];
  lanIps: string[];
  items: ReadinessItem[];
}

export interface LanPeer {
  hostKey: string;
  name: string;
  os: string;
  platform: string;
  relayServer: string;
  controlCode: string;
  lanIps: string[];
  locked: boolean;
  sourceIp: string;
  lastSeen: number;
}

export interface DirectTargetCheck {
  normalized: string;
  kind: string;
  reachableUdp: boolean;
}

export type UnlockResult =
  | "unlocked"
  | "notLocked"
  | "failed"
  | "circuitOpen"
  | "daemonRequired"
  | "unsupported";

export interface LockState {
  locked: boolean;
  canUnlock: boolean;
  result?: UnlockResult;
}

export interface Chroma444Status {
  supported: boolean;
  enabled: boolean;
  active: boolean;
  detail: string | null;
}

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
  session?: SessionOverrides | null;
}

export interface QualityPrefs {
  sessionDefaults?: SessionOverrides | null;
  enhance?: string | null;
  defaultQuality?: {
    fps: number;
    bitrateKbps: number;
    maxShort: number;
    adaptive: boolean;
    codec: string;
  } | null;
  localCursor?: boolean | null;
  scrollStyle?: string | null;
  toolbarEdge?: string | null;
  route?: string | null;
  audioDefault?: boolean | null;
  devicePrefs?: Record<string, SavedDeviceSessionPref> | null;
}

export interface QualityPrefsPatch {
  sessionDefaults?: SessionOverrides | null;
  enhance?: string | null;
  defaultQuality?: QualityPrefs["defaultQuality"];
  localCursor?: boolean | null;
  scrollStyle?: string | null;
  toolbarEdge?: string | null;
  route?: string | null;
  audioDefault?: boolean | null;
  deviceKey?: string | null;
  devicePref?: SavedDeviceSessionPref | null;
  devicePrefs?: Record<string, SavedDeviceSessionPref> | null;
}

export interface AccountPreferencesReply {
  preferences: Record<string, unknown>;
  updatedAt: number;
}

export function isDesktopCustomAvailable(): boolean {
  return api.kind === "desktop";
}

function call<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  if (!isDesktopCustomAvailable()) {
    return Promise.reject(new Error("Desktop-only feature"));
  }
  return invoke<T>(cmd, args);
}

export const phase2Api = {
  accountStatus: () => call<AccountStatus>("custom_account_status"),
  accountLogin: (serverUrl: string, username: string, password: string) =>
    call<AccountStatus>("custom_account_login", { serverUrl, username, password }),
  accountRegister: (serverUrl: string, username: string, password: string, inviteCode: string) =>
    call<AccountStatus>("custom_account_register", { serverUrl, username, password, inviteCode }),
  accountLogout: () => call<AccountStatus>("custom_account_logout"),
  accountChangePassword: (currentPassword: string, newPassword: string) =>
    call<void>("custom_account_change_password", { currentPassword, newPassword }),
  chroma444Status: () => call<Chroma444Status>("custom_chroma444_status"),
  chroma444Set: (enabled: boolean) => call<Chroma444Status>("custom_chroma444_set", { enabled }),
  qualityPrefsGet: () => call<QualityPrefs>("custom_quality_prefs_get"),
  qualityPrefsSave: (patch: QualityPrefsPatch) =>
    call<QualityPrefs>("custom_quality_prefs_save", { patch }),
  accountPreferencesGet: () => call<AccountPreferencesReply>("custom_account_preferences_get"),
  accountPreferencesSave: (preferences: Record<string, unknown>) =>
    call<AccountPreferencesReply>("custom_account_preferences_save", { preferences }),
  accountDevices: () => call<CloudDevice[]>("custom_account_devices"),
  accountSyncRelays: () =>
    call<{ id: number; name: string; server: string; fingerprint: string; isPrimary: boolean }[]>(
      "custom_account_sync_relays",
    ),
  accountPatchDevice: (
    deviceId: string,
    alias: string | null,
    groupName: string | null,
    config?: Record<string, unknown> | null,
  ) =>
    call<void>("custom_account_patch_device", {
      deviceId,
      alias,
      groupName,
      config: config ?? null,
    }),
  accountDeleteDevice: (deviceId: string) =>
    call<void>("custom_account_delete_device", { deviceId }),
  accountKickDevice: (deviceId: string) =>
    call<void>("custom_account_kick_device", { deviceId }),
  accountWakeDevice: (deviceId: string, mac?: string | null) =>
    call<{ ok: boolean; jobIds?: string[]; onlineHelpers?: number }>("custom_account_wake_device", {
      deviceId,
      mac: mac ?? null,
    }),
  guestCodeCreate: (label?: string | null, ttlSecs = 900) =>
    call<GuestCodeInfo>("custom_guest_code_create", { label: label ?? null, ttlSecs }),
  guestCodeRedeem: (serverUrl: string, code: string) =>
    call<GuestCodeInfo>("custom_guest_code_redeem", { serverUrl, code }),

  vaultList: () => call<VaultEntryMeta[]>("custom_vault_list"),
  vaultSave: (hostKey: string, password: string, autoUnlock: boolean, requireBiometric: boolean) =>
    call<VaultEntryMeta>("custom_vault_save", {
      hostKey,
      password,
      autoUnlock,
      requireBiometric,
    }),
  vaultUpdateFlags: (hostKey: string, autoUnlock: boolean, requireBiometric: boolean) =>
    call<VaultEntryMeta>("custom_vault_update_flags", {
      hostKey,
      autoUnlock,
      requireBiometric,
    }),
  vaultDelete: (hostKey: string) => call<void>("custom_vault_delete", { hostKey }),
  vaultReadForUnlock: (hostKey: string, reason?: string) =>
    call<string>("custom_vault_read_for_unlock", { hostKey, reason: reason ?? null }),

  readinessCheck: () => call<ReadinessReport>("custom_readiness_check"),
  setUnlockDaemon: (on: boolean) => call<string>("custom_set_unlock_daemon", { on }),

  wolSendLocal: (mac: string, broadcastIp?: string | null) =>
    call<void>("custom_wol_send_local", { mac, broadcastIp: broadcastIp ?? null }),
  lanPeers: () => call<LanPeer[]>("custom_lan_peers"),
  checkDirectTarget: (addr: string) =>
    call<DirectTargetCheck>("custom_check_direct_target", { addr }),
};
