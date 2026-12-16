// Isolated Phase 3 Dual-Pane File Manager with transfer queue and `.airhand.part` breakpoint resume.
import { useCallback, useEffect, useRef, useState } from "react";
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
  total: number;
  done: number;
  resumedFrom: number;
  state: "queued" | "running" | "done" | "error" | "cancelled";
  error?: string;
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
  const [remoteRoots, setRemoteRoots] = useState<FsEntry[]>([]);
  const [remotePath, setRemotePath] = useState("");
  const [remoteDropTarget, setRemoteDropTarget] = useState("");
  const [remoteEntries, setRemoteEntries] = useState<FsEntry[]>([]);
  const [jobs, setJobs] = useState<TransferJob[]>([]);
  const [error, setError] = useState<string | null>(null);
  const cancelledRef = useRef(new Set<number>());
  const nextJobId = useRef(1);

  const loadLocal = useCallback(async (path: string) => {
    const resp = await phase3Api.localFs({ op: "list", reqId: 0, path });
    if (resp.op === "list") {
      setLocalPath(resp.path);
      setLocalEntries(resp.entries);
    } else if (resp.op === "error") {
      setError(`本地目录错误：${resp.message}`);
    }
  }, []);

  const loadRemote = useCallback(
    async (path: string) => {
      const resp = await s.fsRequest({ op: "list", path });
      if (resp.op === "list") {
        setRemotePath(resp.path);
        setRemoteEntries(resp.entries);
      } else if (resp.op === "error") {
        setError(`远端目录错误：${resp.message}`);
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
        }
        if (rr.op === "roots") {
          setRemoteRoots(rr.roots);
          setRemoteDropTarget(rr.dropTarget);
          await loadRemote(rr.dropTarget || rr.home);
        }
      } catch (e) {
        if (active) setError(String(e));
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
        total: entry.size,
        done: 0,
        resumedFrom: 0,
        state: "running",
      },
      ...prev,
    ]);
    try {
      // Check remote `.airhand.part` offset for automatic breakpoint resume.
      const st = await s.fsRequest({ op: "stat", path: dstPath });
      let offset = st.op === "stat" && st.partialSize > 0 && st.partialSize < entry.size ? st.partialSize : 0;
      if (offset > 0) {
        updateJob(id, { done: offset, resumedFrom: offset });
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
        total: entry.size,
        done: 0,
        resumedFrom: 0,
        state: "running",
      },
      ...prev,
    ]);
    try {
      // Check local `.airhand.part` offset for automatic breakpoint resume.
      const st = await phase3Api.localFs({ op: "stat", reqId: 0, path: dstPath });
      let offset = st.op === "stat" && st.partialSize > 0 && st.partialSize < entry.size ? st.partialSize : 0;
      if (offset > 0) {
        updateJob(id, { done: offset, resumedFrom: offset });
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

  const createFolder = async (side: "local" | "remote") => {
    const name = window.prompt("新建文件夹名称：");
    if (!name?.trim()) return;
    const base = side === "local" ? localPath : remotePath;
    if (!base) return;
    const target = joinPath(base, name.trim());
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

  return (
    <div role="dialog" aria-label="双栏文件管理器" className="custom-fm-dialog">
      <header className="custom-fm-head">
        <div className="custom-form-row">
          <strong>双栏文件传输 · {s.hostName || s.code}</strong>
          <span className="custom-pill-tag">断点续传</span>
          {remoteDropTarget && (
            <span className="field-hint">默认目录：{remoteDropTarget}</span>
          )}
        </div>
        <button type="button" className="ghost-btn small" onClick={onClose}>
          关闭
        </button>
      </header>

      <div className="custom-fm-body">
        {/* Left: Local Pane */}
        <Pane
          title="本机文件"
          roots={localRoots}
          path={localPath}
          entries={localEntries}
          actionLabel="上传 →"
          onOpen={(e) => (e.isDir ? void loadLocal(e.path) : void runUpload(e))}
          onUp={() => localPath && void loadLocal(parentPath(localPath))}
          onRoot={(p) => void loadLocal(p)}
          onRefresh={() => localPath && void loadLocal(localPath)}
          onMkdir={() => void createFolder("local")}
        />
        {/* Right: Remote Pane */}
        <Pane
          title={`远端 · ${s.hostName || s.code}`}
          roots={remoteRoots}
          path={remotePath}
          entries={remoteEntries}
          actionLabel="← 下载"
          onOpen={(e) => (e.isDir ? void loadRemote(e.path) : void runDownload(e))}
          onUp={() => remotePath && void loadRemote(parentPath(remotePath))}
          onRoot={(p) => void loadRemote(p)}
          onRefresh={() => remotePath && void loadRemote(remotePath)}
          onMkdir={() => void createFolder("remote")}
        />
      </div>

      <footer className="custom-fm-foot">
        {error && <div style={{ color: "#f87171", fontSize: 12 }}>{error}</div>}
        {jobs.length === 0 ? (
          <div className="field-hint">双击目录进入；点击文件右侧按钮即可双向传输（中断后重传自动从断点续传）。</div>
        ) : (
          jobs.slice(0, 6).map((j) => {
            const pct = j.total > 0 ? Math.min(100, Math.round((j.done / j.total) * 100)) : 100;
            return (
              <div
                key={j.id}
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 10,
                  fontSize: 12,
                }}
              >
                <span className="badge">{j.direction === "upload" ? "上传" : "下载"}</span>
                <span className="ellipsis" style={{ maxWidth: 220 }}>{j.name}</span>
                <span>
                  {fmtBytes(j.done)} / {fmtBytes(j.total)} ({pct}%)
                </span>
                {j.resumedFrom > 0 && <span className="badge">已续传 {fmtBytes(j.resumedFrom)}</span>}
                <span style={{ color: j.state === "error" ? "#f87171" : j.state === "done" ? "#22c55e" : "inherit" }}>
                  {j.state === "done"
                    ? "完成"
                    : j.state === "error"
                      ? `失败: ${j.error}`
                      : j.state === "cancelled"
                        ? "已取消（下次可续传）"
                        : "传输中…"}
                </span>
                {j.state === "running" && (
                  <button
                    className="text-btn"
                    onClick={() => cancelledRef.current.add(j.id)}
                  >
                    暂停/取消
                  </button>
                )}
              </div>
            );
          })
        )}
      </footer>
    </div>
  );
}

function Pane({
  title,
  roots,
  path,
  entries,
  actionLabel,
  onOpen,
  onUp,
  onRoot,
  onRefresh,
  onMkdir,
}: {
  title: string;
  roots: FsEntry[];
  path: string;
  entries: FsEntry[];
  actionLabel: string;
  onOpen: (e: FsEntry) => void;
  onUp: () => void;
  onRoot: (path: string) => void;
  onRefresh: () => void;
  onMkdir: () => void;
}) {
  return (
    <div className="custom-fm-pane">
      <div className="custom-fm-roots">
        <strong style={{ marginRight: 4, fontSize: "0.88rem" }}>{title}</strong>
        {roots.slice(0, 5).map((r) => (
          <button key={r.path} type="button" className="ghost-btn small" onClick={() => onRoot(r.path)}>
            {r.name}
          </button>
        ))}
      </div>
      <div className="custom-fm-bar">
        <button type="button" className="ghost-btn small" onClick={onUp}>上级</button>
        <span className="ellipsis" style={{ flex: 1, fontSize: "0.8rem", color: "var(--text-2)" }} title={path}>
          {path || "…"}
        </span>
        <button type="button" className="ghost-btn small" onClick={onMkdir}>新建</button>
        <button type="button" className="ghost-btn small" onClick={onRefresh}>刷新</button>
      </div>
      <ul className="custom-fm-list">
        {entries.map((e) => (
          <li key={e.path} className="custom-fm-row">
            <button
              type="button"
              className="text-btn"
              style={{
                flex: 1,
                textAlign: "left",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
              onClick={() => onOpen(e)}
            >
              {e.isDir ? "📁 " : "📄 "}
              {e.name}
            </button>
            {!e.isDir && (
              <>
                <span style={{ fontSize: "0.78rem", color: "var(--text-3)" }}>{fmtBytes(e.size)}</span>
                <button type="button" className="ghost-btn small" onClick={() => onOpen(e)}>
                  {actionLabel}
                </button>
              </>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}
