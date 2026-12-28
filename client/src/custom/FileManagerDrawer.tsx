// Isolated Phase 3 Dual-Pane File Manager with multi-select, overwrite check, rename/delete, sorting & breakpoint resume.
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { RemoteSession } from "../lib/session";
import {
  fmtBytes,
  joinPath,
  parentPath,
  phase3Api,
  type FsEntry,
} from "./phase3-api";

const CHUNK_BYTES = 192 * 1024;

interface TransferJob {
  id: number;
  direction: "upload" | "download";
  name: string;
  srcPath: string;
  dstPath: string;
  entry: FsEntry;
  total: number;
  done: number;
  resumedFrom: number;
  startedAt: number;
  state: "queued" | "running" | "done" | "error" | "cancelled";
  error?: string;
}

type SortKey = "name" | "size" | "mtime";

function fmtSpeed(bytesTransferred: number, startedAt: number): string {
  const sec = Math.max(0.25, (Date.now() - startedAt) / 1000);
  const bps = bytesTransferred / sec;
  if (bps >= 1024 * 1024) return `${(bps / (1024 * 1024)).toFixed(1)} MB/s`;
  return `${Math.round(bps / 1024)} KB/s`;
}

function fmtMtime(mtime: number | null): string {
  if (!mtime) return "—";
  const ms = mtime > 1e12 ? mtime : mtime * 1000;
  const d = new Date(ms);
  if (Number.isNaN(d.getTime())) return "—";
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function buildBreadcrumbs(path: string): { label: string; path: string }[] {
  if (!path) return [];
  const isWin = path.includes("\\");
  if (isWin) {
    const parts = path.split("\\").filter(Boolean);
    let acc = "";
    return parts.map((part, i) => {
      acc = i === 0 ? (part.endsWith(":") ? `${part}\\` : part) : joinPath(acc, part);
      return { label: part, path: acc };
    });
  }
  const parts = path.split("/").filter(Boolean);
  let acc = "";
  return [{ label: "/", path: "/" }, ...parts.map((part) => {
    acc += `/${part}`;
    return { label: part, path: acc };
  })];
}

function FolderSvg() {
  return (
    <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round" className="custom-fm-ico folder" aria-hidden="true">
      <path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2Z" />
    </svg>
  );
}

function FileSvg() {
  return (
    <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" className="custom-fm-ico file" aria-hidden="true">
      <path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8Z" />
      <path d="M14 2v6h6" />
    </svg>
  );
}

export function FileManagerDrawer({
  s,
  onClose,
}: {
  s: RemoteSession;
  onClose: () => void;
}) {
  const [localRoots, setLocalRoots] = useState<FsEntry[]>([]);
  const [localPath, setLocalPath] = useState("");
  const [localEntries, setLocalEntries] = useState<FsEntry[]>([]);
  const [localLoading, setLocalLoading] = useState(true);
  const [remoteRoots, setRemoteRoots] = useState<FsEntry[]>([]);
  const [remotePath, setRemotePath] = useState("");
  const [remoteDropTarget, setRemoteDropTarget] = useState("");
  const [remoteEntries, setRemoteEntries] = useState<FsEntry[]>([]);
  const [remoteLoading, setRemoteLoading] = useState(true);
  const [jobs, setJobs] = useState<TransferJob[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [overwritePrompt, setOverwritePrompt] = useState<{
    direction: "upload" | "download";
    entry: FsEntry;
    dstPath: string;
    existingSize: number;
  } | null>(null);
  const [closeConfirm, setCloseConfirm] = useState(false);
  const cancelledRef = useRef(new Set<number>());
  const unmountedRef = useRef(false);
  const jobsRef = useRef<TransferJob[]>([]);
  const nextJobId = useRef(1);

  useEffect(() => {
    jobsRef.current = jobs;
  }, [jobs]);

  const cancelAllRunning = useCallback(() => {
    for (const j of jobsRef.current) {
      if (j.state === "running") cancelledRef.current.add(j.id);
    }
  }, []);

  useEffect(() => {
    unmountedRef.current = false;
    return () => {
      unmountedRef.current = true;
      cancelAllRunning();
    };
  }, [cancelAllRunning]);

  const requestClose = useCallback(() => {
    const running = jobsRef.current.some((j) => j.state === "running");
    if (running) {
      setCloseConfirm(true);
      return;
    }
    onClose();
  }, [onClose]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      const target = e.target as HTMLElement | null;
      if (target && (target.tagName === "INPUT" || target.tagName === "TEXTAREA")) {
        return;
      }
      if (overwritePrompt) {
        setOverwritePrompt(null);
        return;
      }
      if (closeConfirm) {
        setCloseConfirm(false);
        return;
      }
      requestClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [overwritePrompt, closeConfirm, requestClose]);

  const loadLocal = useCallback(async (path: string) => {
    setLocalLoading(true);
    try {
      const resp = await phase3Api.localFs({ op: "list", reqId: 0, path });
      if (unmountedRef.current) return;
      if (resp.op === "list") {
        setLocalPath(resp.path);
        setLocalEntries(resp.entries);
        setError(null);
      } else if (resp.op === "error") {
        setError(`本地目录错误：${resp.message}`);
      }
    } finally {
      if (!unmountedRef.current) setLocalLoading(false);
    }
  }, []);

  const loadRemote = useCallback(
    async (path: string) => {
      setRemoteLoading(true);
      try {
        const resp = await s.fsRequest({ op: "list", path });
        if (unmountedRef.current) return;
        if (resp.op === "list") {
          setRemotePath(resp.path);
          setRemoteEntries(resp.entries);
          setError(null);
        } else if (resp.op === "error") {
          setError(`远端目录错误：${resp.message}`);
        }
      } finally {
        if (!unmountedRef.current) setRemoteLoading(false);
      }
    },
    [s],
  );

  useEffect(() => {
    let active = true;
    void (async () => {
      try {
        const [lr, rr] = await Promise.all([
          phase3Api.localFs({ op: "roots", reqId: 0 }),
          s.fsRequest({ op: "roots" }),
        ]);
        if (!active) return;
        if (lr.op === "roots") {
          setLocalRoots(lr.roots);
          await loadLocal(lr.home);
        } else {
          setLocalLoading(false);
        }
        if (rr.op === "roots") {
          setRemoteRoots(rr.roots);
          setRemoteDropTarget(rr.dropTarget);
          await loadRemote(rr.dropTarget || rr.home);
        } else {
          setRemoteLoading(false);
        }
      } catch (e) {
        if (active) {
          setError(String(e));
          setLocalLoading(false);
          setRemoteLoading(false);
        }
      }
    })();
    return () => {
      active = false;
    };
  }, [loadLocal, loadRemote, s]);

  const updateJob = (id: number, patch: Partial<TransferJob>) => {
    if (unmountedRef.current) return;
    setJobs((prev) => prev.map((j) => (j.id === id ? { ...j, ...patch } : j)));
  };

  const runUpload = async (entry: FsEntry, opts?: { forceOverwrite?: boolean; reuseJobId?: number }) => {
    if (entry.isDir || !remotePath) return;
    const dstPath = joinPath(remotePath, entry.name);
    const st = await s.fsRequest({ op: "stat", path: dstPath });
    if (!opts?.forceOverwrite && st.op === "stat" && st.exists && st.partialSize === 0) {
      setOverwritePrompt({ direction: "upload", entry, dstPath, existingSize: st.size });
      return;
    }
    const id = opts?.reuseJobId ?? nextJobId.current++;
    cancelledRef.current.delete(id);
    if (opts?.reuseJobId !== undefined) {
      updateJob(id, { state: "running", error: undefined, startedAt: Date.now() });
    } else {
      setJobs((prev) => [
        {
          id,
          direction: "upload",
          name: entry.name,
          srcPath: entry.path,
          dstPath,
          entry,
          total: entry.size,
          done: 0,
          resumedFrom: 0,
          startedAt: Date.now(),
          state: "running",
        },
        ...prev,
      ]);
    }
    try {
      let offset = st.op === "stat" && st.partialSize > 0 && st.partialSize < entry.size ? st.partialSize : 0;
      if (offset > 0) {
        updateJob(id, { done: offset, resumedFrom: offset, startedAt: Date.now() });
      }
      if (entry.size === 0) {
        const ack = await s.fsRequest({
          op: "writeChunk",
          path: dstPath,
          offset: 0,
          dataB64: "",
          finish: true,
        });
        if (ack.op === "error") throw new Error(ack.message);
      } else {
        while (offset < entry.size) {
          if (cancelledRef.current.has(id) || unmountedRef.current) {
            updateJob(id, { state: "cancelled" });
            return;
          }
          const rd = await phase3Api.localFs({
            op: "readChunk",
            reqId: 0,
            path: entry.path,
            offset,
            len: CHUNK_BYTES,
          });
          if (rd.op !== "readChunk") {
            throw new Error(rd.op === "error" ? rd.message : "读取本地文件失败");
          }
          const ack = await s.fsRequest({
            op: "writeChunk",
            path: dstPath,
            offset,
            dataB64: rd.dataB64,
            finish: rd.eof,
          });
          if (ack.op !== "writeAck") {
            throw new Error(ack.op === "error" ? ack.message : "写入远端失败");
          }
          offset = ack.writtenOffset;
          updateJob(id, { done: offset });
          if (rd.eof) break;
        }
      }
      updateJob(id, { done: entry.size, state: "done" });
      await loadRemote(remotePath);
    } catch (e) {
      updateJob(id, { state: "error", error: String(e) });
    }
  };

  const runDownload = async (entry: FsEntry, opts?: { forceOverwrite?: boolean; reuseJobId?: number }) => {
    if (entry.isDir || !localPath) return;
    const dstPath = joinPath(localPath, entry.name);
    const st = await phase3Api.localFs({ op: "stat", reqId: 0, path: dstPath });
    if (!opts?.forceOverwrite && st.op === "stat" && st.exists && st.partialSize === 0) {
      setOverwritePrompt({ direction: "download", entry, dstPath, existingSize: st.size });
      return;
    }
    const id = opts?.reuseJobId ?? nextJobId.current++;
    cancelledRef.current.delete(id);
    if (opts?.reuseJobId !== undefined) {
      updateJob(id, { state: "running", error: undefined, startedAt: Date.now() });
    } else {
      setJobs((prev) => [
        {
          id,
          direction: "download",
          name: entry.name,
          srcPath: entry.path,
          dstPath,
          entry,
          total: entry.size,
          done: 0,
          resumedFrom: 0,
          startedAt: Date.now(),
          state: "running",
        },
        ...prev,
      ]);
    }
    try {
      let offset = st.op === "stat" && st.partialSize > 0 && st.partialSize < entry.size ? st.partialSize : 0;
      if (offset > 0) {
        updateJob(id, { done: offset, resumedFrom: offset, startedAt: Date.now() });
      }
      if (entry.size === 0) {
        const ack = await phase3Api.localFs({
          op: "writeChunk",
          reqId: 0,
          path: dstPath,
          offset: 0,
          dataB64: "",
          finish: true,
        });
        if (ack.op === "error") throw new Error(ack.message);
      } else {
        while (offset < entry.size) {
          if (cancelledRef.current.has(id) || unmountedRef.current) {
            updateJob(id, { state: "cancelled" });
            return;
          }
          const rd = await s.fsRequest({
            op: "readChunk",
            path: entry.path,
            offset,
            len: CHUNK_BYTES,
          });
          if (rd.op !== "readChunk") {
            throw new Error(rd.op === "error" ? rd.message : "读取远端文件失败");
          }
          const ack = await phase3Api.localFs({
            op: "writeChunk",
            reqId: 0,
            path: dstPath,
            offset,
            dataB64: rd.dataB64,
            finish: rd.eof,
          });
          if (ack.op !== "writeAck") {
            throw new Error(ack.op === "error" ? ack.message : "写入本地失败");
          }
          offset = ack.writtenOffset;
          updateJob(id, { done: offset });
          if (rd.eof) break;
        }
      }
      updateJob(id, { done: entry.size, state: "done" });
      await loadLocal(localPath);
    } catch (e) {
      updateJob(id, { state: "error", error: String(e) });
    }
  };

  const runBatchTransfer = async (direction: "upload" | "download", list: FsEntry[]) => {
    const files = list.filter((e) => !e.isDir);
    for (const file of files) {
      if (unmountedRef.current) break;
      if (direction === "upload") await runUpload(file, { forceOverwrite: files.length > 1 });
      else await runDownload(file, { forceOverwrite: files.length > 1 });
    }
  };

  const createFolder = async (side: "local" | "remote", folderName: string) => {
    const trimmed = folderName.trim();
    if (!trimmed || trimmed.includes("/") || trimmed.includes("\\") || trimmed === "..") {
      setError("文件夹名称不能包含路径分隔符或 ..");
      return;
    }
    const base = side === "local" ? localPath : remotePath;
    if (!base) return;
    const target = joinPath(base, trimmed);
    const resp =
      side === "local"
        ? await phase3Api.localFs({ op: "mkdir", reqId: 0, path: target })
        : await s.fsRequest({ op: "mkdir", path: target });
    if (resp.op === "error") {
      setError(resp.message);
    } else if (side === "local") {
      await loadLocal(localPath);
    } else {
      await loadRemote(remotePath);
    }
  };

  const renameEntry = async (side: "local" | "remote", entry: FsEntry, nextName: string) => {
    const trimmed = nextName.trim();
    if (!trimmed || trimmed === entry.name) return;
    if (trimmed.includes("/") || trimmed.includes("\\") || trimmed === "..") {
      setError("新名称不能包含路径分隔符或 ..");
      return;
    }
    const base = side === "local" ? localPath : remotePath;
    const to = joinPath(base, trimmed);
    const resp =
      side === "local"
        ? await phase3Api.localFs({ op: "rename", reqId: 0, from: entry.path, to })
        : await s.fsRequest({ op: "rename", from: entry.path, to });
    if (resp.op === "error") {
      setError(resp.message);
    } else if (side === "local") {
      await loadLocal(localPath);
    } else {
      await loadRemote(remotePath);
    }
  };

  const removeEntries = async (side: "local" | "remote", list: FsEntry[]) => {
    for (const entry of list) {
      const resp =
        side === "local"
          ? await phase3Api.localFs({ op: "remove", reqId: 0, path: entry.path })
          : await s.fsRequest({ op: "remove", path: entry.path });
      if (resp.op === "error") {
        setError(resp.message);
        break;
      }
    }
    if (side === "local") await loadLocal(localPath);
    else await loadRemote(remotePath);
  };

  const hasFinishedJobs = jobs.some((j) => j.state === "done" || j.state === "cancelled");

  return (
    <div
      className="custom-fm-backdrop"
      onClick={requestClose}
      onMouseDown={(e) => e.stopPropagation()}
      onKeyDown={(e) => e.stopPropagation()}
    >
      <div
        role="dialog"
        aria-modal="true"
        aria-label="双栏文件传输"
        className="custom-fm-dialog"
        onClick={(e) => e.stopPropagation()}
      >
        <header className="custom-fm-head">
          <div className="custom-fm-head-left">
            <span className="custom-fm-title">文件传输</span>
            <span className="custom-pill-tag">{s.hostName || s.code}</span>
            <span className="custom-pill-tag good">断点续传</span>
            {remoteDropTarget && (
              <span className="custom-fm-hint ellipsis" title={remoteDropTarget}>
                默认接收目录：{remoteDropTarget}
              </span>
            )}
          </div>
          <button
            type="button"
            className="custom-fm-close"
            onClick={requestClose}
            aria-label="关闭文件传输"
            title="关闭 (Esc)"
          >
            ✕
          </button>
        </header>

        {error && (
          <div className="custom-fm-error" role="alert">
            <span>{error}</span>
            <button type="button" className="text-btn" onClick={() => setError(null)}>
              关闭
            </button>
          </div>
        )}

        {overwritePrompt && (
          <div className="custom-fm-error" role="alert" style={{ background: "rgba(245, 158, 11, 0.14)", borderColor: "rgba(245, 158, 11, 0.35)" }}>
            <span>
              目标目录已存在同名文件「{overwritePrompt.entry.name}」（{fmtBytes(overwritePrompt.existingSize)}），是否覆盖？
            </span>
            <div style={{ display: "flex", gap: 8 }}>
              <button
                type="button"
                className="primary-btn small"
                onClick={() => {
                  const p = overwritePrompt;
                  setOverwritePrompt(null);
                  if (p.direction === "upload") void runUpload(p.entry, { forceOverwrite: true });
                  else void runDownload(p.entry, { forceOverwrite: true });
                }}
              >
                覆盖传输
              </button>
              <button type="button" className="ghost-btn small" onClick={() => setOverwritePrompt(null)}>
                取消
              </button>
            </div>
          </div>
        )}

        {closeConfirm && (
          <div className="custom-fm-error" role="alert" style={{ background: "rgba(239, 68, 68, 0.14)", borderColor: "rgba(239, 68, 68, 0.35)" }}>
            <span>仍有文件正在传输，关闭窗口将暂停当前传输任务（已传进度会保留支持续传）。</span>
            <div style={{ display: "flex", gap: 8 }}>
              <button
                type="button"
                className="primary-btn small"
                onClick={() => {
                  cancelAllRunning();
                  setCloseConfirm(false);
                  onClose();
                }}
              >
                暂停并关闭
              </button>
              <button type="button" className="ghost-btn small" onClick={() => setCloseConfirm(false)}>
                继续传输
              </button>
            </div>
          </div>
        )}

        <div className="custom-fm-body">
          <Pane
            title="本机文件"
            accent="local"
            roots={localRoots}
            path={localPath}
            entries={localEntries}
            loading={localLoading}
            actionLabel="上传 →"
            onOpen={(e) => (e.isDir ? void loadLocal(e.path) : void runUpload(e))}
            onBatchTransfer={(list) => void runBatchTransfer("upload", list)}
            onRename={(entry, name) => void renameEntry("local", entry, name)}
            onDelete={(list) => void removeEntries("local", list)}
            onUp={() => localPath && void loadLocal(parentPath(localPath))}
            onRoot={(p) => void loadLocal(p)}
            onRefresh={() => localPath && void loadLocal(localPath)}
            onMkdir={(name) => void createFolder("local", name)}
          />
          <Pane
            title={`远端 · ${s.hostName || s.code}`}
            accent="remote"
            roots={remoteRoots}
            path={remotePath}
            entries={remoteEntries}
            loading={remoteLoading}
            actionLabel="← 下载"
            onOpen={(e) => (e.isDir ? void loadRemote(e.path) : void runDownload(e))}
            onBatchTransfer={(list) => void runBatchTransfer("download", list)}
            onRename={(entry, name) => void renameEntry("remote", entry, name)}
            onDelete={(list) => void removeEntries("remote", list)}
            onUp={() => remotePath && void loadRemote(parentPath(remotePath))}
            onRoot={(p) => void loadRemote(p)}
            onRefresh={() => remotePath && void loadRemote(remotePath)}
            onMkdir={(name) => void createFolder("remote", name)}
          />
        </div>

        <footer className="custom-fm-foot">
          <div className="custom-fm-foot-head">
            <span className="custom-fm-foot-title">
              传输队列{jobs.length > 0 ? `（${jobs.length}）` : ""}
            </span>
            {hasFinishedJobs && (
              <button
                type="button"
                className="text-btn"
                onClick={() => setJobs((prev) => prev.filter((j) => j.state === "running" || j.state === "error"))}
              >
                清空已完成
              </button>
            )}
          </div>
          {jobs.length === 0 ? (
            <div className="custom-fm-foot-empty">
              双击文件夹进入目录，双击文件或勾选多选后批量传输；支持路径直输、重命名、删除与断点续传。
            </div>
          ) : (
            <div className="custom-fm-jobs">
              {jobs.slice(0, 12).map((j) => {
                const pct = j.total > 0 ? Math.min(100, Math.round((j.done / j.total) * 100)) : 100;
                return (
                  <div key={j.id} className="custom-fm-job">
                    <div className="custom-fm-job-top">
                      <span className={`custom-fm-dir ${j.direction}`}>
                        {j.direction === "upload" ? "上传 ↑" : "下载 ↓"}
                      </span>
                      <span className="custom-fm-job-name ellipsis" title={j.name}>
                        {j.name}
                      </span>
                      <span className="custom-fm-job-bytes">
                        {fmtBytes(j.done)} / {fmtBytes(j.total)} ({pct}%)
                        {j.state === "running" && j.done > j.resumedFrom
                          ? ` · ${fmtSpeed(j.done - j.resumedFrom, j.startedAt)}`
                          : ""}
                      </span>
                      {j.resumedFrom > 0 && (
                        <span className="custom-pill-tag">已续传 {fmtBytes(j.resumedFrom)}</span>
                      )}
                      <span className={`custom-fm-job-state ${j.state}`}>
                        {j.state === "done"
                          ? "已完成"
                          : j.state === "error"
                            ? `失败：${j.error}`
                            : j.state === "cancelled"
                              ? "已暂停（可续传）"
                              : "传输中…"}
                      </span>
                      {j.state === "running" && (
                        <button
                          type="button"
                          className="ah-mini-btn danger"
                          onClick={() => cancelledRef.current.add(j.id)}
                        >
                          暂停
                        </button>
                      )}
                      {(j.state === "cancelled" || j.state === "error") && (
                        <button
                          type="button"
                          className="ah-mini-btn"
                          onClick={() =>
                            j.direction === "upload"
                              ? void runUpload(j.entry, { forceOverwrite: true, reuseJobId: j.id })
                              : void runDownload(j.entry, { forceOverwrite: true, reuseJobId: j.id })
                          }
                        >
                          续传
                        </button>
                      )}
                    </div>
                    <div className="custom-progress-track">
                      <div
                        className={`custom-progress-fill ${j.state}`}
                        style={{ width: `${pct}%` }}
                      />
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </footer>
      </div>
    </div>
  );
}

function Pane({
  title,
  accent,
  roots,
  path,
  entries,
  loading,
  actionLabel,
  onOpen,
  onBatchTransfer,
  onRename,
  onDelete,
  onUp,
  onRoot,
  onRefresh,
  onMkdir,
}: {
  title: string;
  accent: "local" | "remote";
  roots: FsEntry[];
  path: string;
  entries: FsEntry[];
  loading: boolean;
  actionLabel: string;
  onOpen: (e: FsEntry) => void;
  onBatchTransfer: (list: FsEntry[]) => void;
  onRename: (entry: FsEntry, nextName: string) => void;
  onDelete: (list: FsEntry[]) => void;
  onUp: () => void;
  onRoot: (path: string) => void;
  onRefresh: () => void;
  onMkdir: (name: string) => void;
}) {
  const [filter, setFilter] = useState("");
  const [showHidden, setShowHidden] = useState(false);
  const [creating, setCreating] = useState(false);
  const [newName, setNewName] = useState("");
  const [editingPath, setEditingPath] = useState(false);
  const [pathDraft, setPathDraft] = useState("");
  const [sortKey, setSortKey] = useState<SortKey>("name");
  const [sortAsc, setSortAsc] = useState(true);
  const [selected, setSelected] = useState<Set<string>>(() => new Set());
  const [renaming, setRenaming] = useState<FsEntry | null>(null);
  const [renameDraft, setRenameDraft] = useState("");
  const [confirmDelete, setConfirmDelete] = useState<FsEntry[] | null>(null);
  const lastClickedIdx = useRef<number | null>(null);

  useEffect(() => {
    setSelected(new Set());
    setRenaming(null);
    setConfirmDelete(null);
    lastClickedIdx.current = null;
  }, [path]);

  const crumbs = useMemo(() => buildBreadcrumbs(path), [path]);

  const visibleEntries = useMemo(() => {
    const q = filter.trim().toLowerCase();
    const list = entries.filter((e) => {
      if (!showHidden && e.name.startsWith(".")) return false;
      return !q || e.name.toLowerCase().includes(q);
    });
    const dir = sortAsc ? 1 : -1;
    return [...list].sort((a, b) => {
      if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
      if (sortKey === "size") return (a.size - b.size) * dir;
      if (sortKey === "mtime") return ((a.mtime ?? 0) - (b.mtime ?? 0)) * dir;
      return a.name.localeCompare(b.name, "zh-CN") * dir;
    });
  }, [entries, filter, showHidden, sortKey, sortAsc]);

  const toggleSort = (key: SortKey) => {
    if (sortKey === key) setSortAsc((v) => !v);
    else {
      setSortKey(key);
      setSortAsc(key === "name");
    }
  };

  const selectedEntries = useMemo(
    () => visibleEntries.filter((e) => selected.has(e.path)),
    [visibleEntries, selected],
  );
  const selectedFiles = useMemo(() => selectedEntries.filter((e) => !e.isDir), [selectedEntries]);

  const toggleSelect = (entry: FsEntry, idx: number, shiftKey: boolean) => {
    setSelected((prev) => {
      const next = new Set(prev);
      if (shiftKey && lastClickedIdx.current !== null) {
        const start = Math.min(lastClickedIdx.current, idx);
        const end = Math.max(lastClickedIdx.current, idx);
        for (let i = start; i <= end; i += 1) {
          const item = visibleEntries[i];
          if (item) next.add(item.path);
        }
      } else if (next.has(entry.path)) {
        next.delete(entry.path);
      } else {
        next.add(entry.path);
      }
      return next;
    });
    lastClickedIdx.current = idx;
  };

  return (
    <section className={`custom-fm-pane ${accent}`}>
      <div className="custom-fm-pane-head">
        <div className="custom-fm-pane-title-row">
          <span className={`custom-fm-pane-dot ${accent}`} />
          <strong className="custom-fm-pane-title ellipsis">{title}</strong>
          <span className="custom-fm-pane-count">{visibleEntries.length} 项</span>
          {selectedEntries.length > 0 && (
            <div style={{ marginLeft: "auto", display: "flex", gap: 6, alignItems: "center" }}>
              {selectedFiles.length > 0 && (
                <button
                  type="button"
                  className="custom-fm-row-btn primary"
                  onClick={() => {
                    onBatchTransfer(selectedFiles);
                    setSelected(new Set());
                  }}
                >
                  {actionLabel} ({selectedFiles.length})
                </button>
              )}
              <button
                type="button"
                className="ah-mini-btn danger"
                onClick={() => setConfirmDelete(selectedEntries)}
              >
                删除 ({selectedEntries.length})
              </button>
              <button
                type="button"
                className="custom-fm-tool-btn"
                onClick={() => setSelected(new Set())}
              >
                取消选定
              </button>
            </div>
          )}
        </div>
        <div className="custom-fm-roots" style={{ overflowX: "auto", flexWrap: "nowrap" }}>
          {roots.map((r) => (
            <button
              key={r.path}
              type="button"
              className={`custom-fm-root-pill ${path === r.path ? "active" : ""}`}
              style={{ flexShrink: 0 }}
              onClick={() => onRoot(r.path)}
            >
              {r.name}
            </button>
          ))}
        </div>
      </div>

      <div className="custom-fm-bar">
        <button type="button" className="custom-fm-tool-btn" onClick={onUp} title="返回上级目录">
          ↑ 上级
        </button>
        {editingPath ? (
          <form
            className="custom-fm-path"
            style={{ display: "flex", gap: 4, flex: 1 }}
            onSubmit={(e) => {
              e.preventDefault();
              const next = pathDraft.trim();
              setEditingPath(false);
              if (next && next !== path) onRoot(next);
            }}
          >
            <input
              type="text"
              className="custom-input"
              autoFocus
              value={pathDraft}
              onChange={(e) => setPathDraft(e.currentTarget.value)}
              onKeyDown={(e) => {
                if (e.key === "Escape") {
                  e.stopPropagation();
                  setEditingPath(false);
                }
              }}
              onBlur={() => setEditingPath(false)}
              style={{ height: 26, fontSize: 12, flex: 1 }}
            />
          </form>
        ) : (
          <nav
            className="custom-fm-path custom-fm-crumbs"
            aria-label={`${title} 路径`}
            title={`${path}（双击可直接编辑路径）`}
            onDoubleClick={() => {
              setPathDraft(path);
              setEditingPath(true);
            }}
          >
            {crumbs.length === 0 ? (
              <span>正在加载…</span>
            ) : (
              crumbs.map((c, idx) => (
                <span key={c.path} className="custom-fm-crumb-wrap">
                  {idx > 0 && <span className="custom-fm-crumb-sep">/</span>}
                  <button
                    type="button"
                    className={`custom-fm-crumb ${idx === crumbs.length - 1 ? "current" : ""}`}
                    onClick={() => onRoot(c.path)}
                  >
                    {c.label}
                  </button>
                </span>
              ))
            )}
          </nav>
        )}
        <input
          type="search"
          className="custom-fm-filter"
          value={filter}
          onChange={(e) => setFilter(e.currentTarget.value)}
          onKeyDown={(e) => {
            if (e.key === "Escape") {
              e.stopPropagation();
              if (filter) setFilter("");
              else e.currentTarget.blur();
            }
          }}
          placeholder="筛选…"
          aria-label={`${title} 筛选`}
        />
        <button
          type="button"
          className={`custom-fm-tool-btn ${showHidden ? "active" : ""}`}
          onClick={() => setShowHidden((v) => !v)}
          title={showHidden ? "隐藏以点开头的隐藏文件" : "显示隐藏文件"}
        >
          {showHidden ? "隐·开" : "隐藏"}
        </button>
        <button
          type="button"
          className="custom-fm-tool-btn"
          onClick={() => {
            setCreating((v) => !v);
            setNewName("");
          }}
        >
          + 新建
        </button>
        <button type="button" className="custom-fm-tool-btn" onClick={onRefresh} title="刷新当前目录">
          刷新
        </button>
      </div>

      {creating && (
        <form
          className="custom-fm-mkdir"
          onSubmit={(e) => {
            e.preventDefault();
            if (!newName.trim()) return;
            onMkdir(newName);
            setCreating(false);
            setNewName("");
          }}
        >
          <input
            type="text"
            className="custom-input"
            autoFocus
            value={newName}
            onChange={(e) => setNewName(e.currentTarget.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.stopPropagation();
                setCreating(false);
              }
            }}
            placeholder="输入新文件夹名称…"
          />
          <button type="submit" className="primary-btn small">创建</button>
          <button type="button" className="ghost-btn small" onClick={() => setCreating(false)}>取消</button>
        </form>
      )}

      {renaming && (
        <form
          className="custom-fm-mkdir"
          onSubmit={(e) => {
            e.preventDefault();
            if (!renameDraft.trim()) return;
            onRename(renaming, renameDraft);
            setRenaming(null);
            setRenameDraft("");
          }}
        >
          <input
            type="text"
            className="custom-input"
            autoFocus
            value={renameDraft}
            onChange={(e) => setRenameDraft(e.currentTarget.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.stopPropagation();
                setRenaming(null);
              }
            }}
            placeholder="输入新名称…"
          />
          <button type="submit" className="primary-btn small">重命名</button>
          <button type="button" className="ghost-btn small" onClick={() => setRenaming(null)}>取消</button>
        </form>
      )}

      {confirmDelete && (
        <div className="custom-fm-mkdir" role="alert">
          <span style={{ fontSize: 12, flex: 1 }}>
            确认永久删除 {confirmDelete.length === 1 ? `「${confirmDelete[0].name}」` : `${confirmDelete.length} 个项目`}？
          </span>
          <button
            type="button"
            className="ah-mini-btn danger"
            onClick={() => {
              const items = confirmDelete;
              setConfirmDelete(null);
              setSelected(new Set());
              onDelete(items);
            }}
          >
            确认删除
          </button>
          <button type="button" className="ghost-btn small" onClick={() => setConfirmDelete(null)}>
            取消
          </button>
        </div>
      )}

      <div className="custom-fm-cols">
        <button type="button" className="text-btn" style={{ textAlign: "left", padding: 0, fontSize: 11.5 }} onClick={() => toggleSort("name")}>
          名称 {sortKey === "name" ? (sortAsc ? "↑" : "↓") : ""}
        </button>
        <button type="button" className="text-btn" style={{ textAlign: "right", padding: 0, fontSize: 11.5 }} onClick={() => toggleSort("size")}>
          大小 {sortKey === "size" ? (sortAsc ? "↑" : "↓") : ""}
        </button>
        <button type="button" className="text-btn" style={{ textAlign: "right", padding: 0, fontSize: 11.5 }} onClick={() => toggleSort("mtime")}>
          修改时间 / 操作 {sortKey === "mtime" ? (sortAsc ? "↑" : "↓") : ""}
        </button>
      </div>

      <ul className="custom-fm-list" role="list">
        {loading && entries.length === 0 ? (
          <li className="custom-fm-empty">正在读取目录…</li>
        ) : visibleEntries.length === 0 ? (
          <li className="custom-fm-empty">{filter ? "没有匹配的文件" : "当前目录为空"}</li>
        ) : (
          visibleEntries.map((e, idx) => {
            const isSel = selected.has(e.path);
            return (
              <li key={e.path} className={`custom-fm-row ${e.isDir ? "is-dir" : ""} ${isSel ? "selected" : ""}`}>
                <div className="custom-fm-item-btn" style={{ display: "flex", alignItems: "center", gap: 6, cursor: "pointer" }}
                  title={`${e.name}${e.mtime ? ` · ${fmtMtime(e.mtime)}` : ""}（双击打开/传输）`}
                  onClick={(ev) => toggleSelect(e, idx, ev.shiftKey)}
                  onDoubleClick={() => onOpen(e)}
                >
                  <input
                    type="checkbox"
                    checked={isSel}
                    onChange={() => {}}
                    aria-label={`选择 ${e.name}`}
                    style={{ margin: 0, flexShrink: 0 }}
                  />
                  {e.isDir ? <FolderSvg /> : <FileSvg />}
                  <span className="custom-fm-item-name ellipsis">{e.name}</span>
                </div>
                <span className="custom-fm-item-size">{e.isDir ? "文件夹" : fmtBytes(e.size)}</span>
                <span className="custom-fm-item-act" style={{ display: "flex", gap: 4, alignItems: "center", justifyContent: "flex-end" }}>
                  <span className="muted" style={{ fontSize: 11, marginRight: 4, whiteSpace: "nowrap" }}>
                    {fmtMtime(e.mtime)}
                  </span>
                  {e.isDir ? (
                    <button type="button" className="custom-fm-row-btn" onClick={() => onOpen(e)}>
                      打开
                    </button>
                  ) : (
                    <button type="button" className="custom-fm-row-btn primary" onClick={() => onOpen(e)}>
                      {actionLabel}
                    </button>
                  )}
                  <button
                    type="button"
                    className="custom-fm-row-btn"
                    title="重命名"
                    onClick={() => {
                      setRenaming(e);
                      setRenameDraft(e.name);
                    }}
                  >
                    改名
                  </button>
                  <button
                    type="button"
                    className="custom-fm-row-btn"
                    title="删除"
                    onClick={() => setConfirmDelete([e])}
                  >
                    删
                  </button>
                </span>
              </li>
            );
          })
        )}
      </ul>
    </section>
  );
}
