// Pure zero-dependency Phase 3 helpers (importable directly by Node native TS tests).

const filesOnlyCodes = new Set<string>();

export function markFilesOnlyLaunch(code: string) {
  filesOnlyCodes.add(code);
}

export function consumeFilesOnlyLaunch(code: string): boolean {
  return filesOnlyCodes.delete(code);
}

export function fmtBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

export function joinPath(dir: string, name: string): string {
  const sep = dir.includes("\\") ? "\\" : "/";
  const trimmed = dir.endsWith(sep) ? dir.slice(0, -1) : dir;
  return `${trimmed}${sep}${name}`;
}

export function parentPath(path: string): string {
  const sep = path.includes("\\") ? "\\" : "/";
  const trimmed = path.length > 1 && path.endsWith(sep) ? path.slice(0, -1) : path;
  const idx = trimmed.lastIndexOf(sep);
  if (idx <= 0) return sep === "\\" ? `${trimmed.slice(0, 2)}\\` : "/";
  return trimmed.slice(0, idx);
}

export function bytesToBase64(bytes: Uint8Array): string {
  let bin = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}
