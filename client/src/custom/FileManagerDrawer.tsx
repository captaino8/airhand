// Isolated Phase 3 Dual-Pane File Manager with transfer queue and `.airhand.part` breakpoint resume.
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

function fmtSpeed(bytesTransferred: number, startedAt: number): string {
  const sec = Math.max(0.25, (Date.now() - startedAt) / 1000);
  const bps = bytesTransferred / sec;
  if (bps >= 1024 * 1024) return `${(bps / (1024 * 1024)).toFixed(1)} MB/s`;
  return `${Math.round(bps / 1024)} KB/s`;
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
  const cancelledRef = useRef(new Set<number>());
  const nextJobId = useRef(1);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  const loadLocal = useCallback(async (path: string) => {
    setLocalLoading(true);
    try {
      const resp = await phase3Api.localFs({ op: "list", reqId: 0, path });
      if (resp.op === "list") {
        setLocalPath(resp.path);
        setLocalEntries(resp.entries);
        setError(null);
      } else if (resp.op === "error") {
        setError(`本地目录错误：${resp.message}`);
      }
    } finally {
      setLocalLoading(false);
    }
  }, []);

  const loadRemote = useCallback(
    async (path: string) => {
      setRemoteLoading(true);
      try {
        const resp = await s.fsRequest({ op: "list", path });
        if (resp.op === "list") {
          setRemotePath(resp.path);
          setRemoteEntries(resp.entries);
          setError(null);
        } else if (resp.op === "error") {
          setError(`远端目录错误：${resp.message}`);
        }
      } finally {
        setRemoteLoading(false);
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
    setJobs((prev) => prev.map((j) => (j.id === id ? { ...j, ...patch } : j)));
  };

  const runUpload = async (entry: FsEntry) => {
    if (entry.isDir || !remotePath) return;
    const id = nextJobId.current++;
    const dstPath = joinPath(remotePath, entry.name);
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
    try {
      const st = await s.fsRequest({ op: "stat", path: dstPath });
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
          if (cancelledRef.current.has(id)) {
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

  const runDownload = async (entry: FsEntry) => {
    if (entry.isDir || !localPath) return;
    const id = nextJobId.current++;
    const dstPath = joinPath(localPath, entry.name);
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
    try {
      const st = await phase3Api.localFs({ op: "stat", reqId: 0, path: dstPath });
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
          if (cancelledRef.current.has(id)) {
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

  const createFolder = async (side: "local" | "remote", folderName: string) => {
    const trimmed = folderName.trim();
    if (!trimmed) return;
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

  const hasFinishedJobs = jobs.some((j) => j.state === "done" || j.state === "cancelled");

  return (
    <div
      className="custom-fm-backdrop"
      onClick={onClose}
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
            onClick={onClose}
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
              点击文件夹进入目录，点击文件或右侧「上传 / 下载」按钮双向传输；传输中断后重传自动从断点续传。
            </div>
          ) : (
            <div className="custom-fm-jobs">
              {jobs.slice(0, 8).map((j) => {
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
                          className="uu-mini-btn danger"
                          onClick={() => cancelledRef.current.add(j.id)}
                        >
                          暂停
                        </button>
                      )}
                      {(j.state === "cancelled" || j.state === "error") && (
                        <button
                          type="button"
                          className="uu-mini-btn"
                          onClick={() =>
                            j.direction === "upload"
                              ? void runUpload(j.entry)
                              : void runDownload(j.entry)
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
  onUp: () => void;
  onRoot: (path: string) => void;
  onRefresh: () => void;
  onMkdir: (name: string) => void;
}) {
  const [filter, setFilter] = useState("");
  const [showHidden, setShowHidden] = useState(false);
  const [creating, setCreating] = useState(false);
  const [newName, setNewName] = useState("");

  const crumbs = useMemo(() => buildBreadcrumbs(path), [path]);

  const visibleEntries = useMemo(() => {
    const q = filter.trim().toLowerCase();
    const list = entries.filter((e) => {
      if (!showHidden && e.name.startsWith(".")) return false;
      return !q || e.name.toLowerCase().includes(q);
    });
    return [...list].sort((a, b) => {
      if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
      return a.name.localeCompare(b.name, "zh-CN");
    });
  }, [entries, filter, showHidden]);

  return (
    <section className={`custom-fm-pane ${accent}`}>
      <div className="custom-fm-pane-head">
        <div className="custom-fm-pane-title-row">
          <span className={`custom-fm-pane-dot ${accent}`} />
          <strong className="custom-fm-pane-title ellipsis">{title}</strong>
          <span className="custom-fm-pane-count">{visibleEntries.length} 项</span>
        </div>
        <div className="custom-fm-roots">
          {roots.slice(0, 6).map((r) => (
            <button
              key={r.path}
              type="button"
              className={`custom-fm-root-pill ${path === r.path ? "active" : ""}`}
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
        <nav className="custom-fm-path custom-fm-crumbs" aria-label={`${title} 路径`} title={path}>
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
        <input
          type="search"
          className="custom-fm-filter"
          value={filter}
          onChange={(e) => setFilter(e.currentTarget.value)}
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
            placeholder="输入新文件夹名称…"
          />
          <button type="submit" className="primary-btn small">创建</button>
          <button type="button" className="ghost-btn small" onClick={() => setCreating(false)}>取消</button>
        </form>
      )}

      <div className="custom-fm-cols" aria-hidden="true">
        <span>名称</span>
        <span>大小</span>
        <span>操作</span>
      </div>

      <ul className="custom-fm-list" role="list">
        {loading && entries.length === 0 ? (
          <li className="custom-fm-empty">正在读取目录…</li>
        ) : visibleEntries.length === 0 ? (
          <li className="custom-fm-empty">{filter ? "没有匹配的文件" : "当前目录为空"}</li>
        ) : (
          visibleEntries.map((e) => (
            <li key={e.path} className={`custom-fm-row ${e.isDir ? "is-dir" : ""}`}>
              <button
                type="button"
                className="custom-fm-item-btn"
                title={e.name}
                onClick={() => onOpen(e)}
              >
                {e.isDir ? <FolderSvg /> : <FileSvg />}
                <span className="custom-fm-item-name ellipsis">{e.name}</span>
              </button>
              <span className="custom-fm-item-size">{e.isDir ? "文件夹" : fmtBytes(e.size)}</span>
              <span className="custom-fm-item-act">
                {e.isDir ? (
                  <button type="button" className="custom-fm-row-btn" onClick={() => onOpen(e)}>
                    打开
                  </button>
                ) : (
                  <button type="button" className="custom-fm-row-btn primary" onClick={() => onOpen(e)}>
                    {actionLabel}
                  </button>
                )}
              </span>
            </li>
          ))
        )}
      </ul>
    </section>
  );
}
