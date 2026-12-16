//! Embedded zero-dependency single-page Admin Console (`/admin`) for `airhand-account-server`.
//!
//! Serves directly from the Rust binary when `ACCOUNT_ADMIN_ENABLED=true`.
//! Manage dynamic relay servers, inspect online devices, trigger remote kicks, revoke lost-device
//! JWT sessions (Kill-Switch), and review security audit logs.

pub const ADMIN_HTML: &str = r##"<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Airhand Account Admin</title>
<style>
  :root { color-scheme: dark; --bg:#0b1020; --card:#131b2e; --border:#25314d; --text:#e5ecf6; --muted:#94a3b8; --accent:#3b82f6; --ok:#22c55e; --bad:#ef4444; }
  * { box-sizing:border-box; }
  body { margin:0; font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; background:var(--bg); color:var(--text); }
  .wrap { max-width:1120px; margin:0 auto; padding:24px 18px 60px; }
  h1 { font-size:20px; margin:0 0 6px; }
  h2 { font-size:15px; margin:0 0 12px; color:#cbd5e1; }
  .row { display:flex; gap:10px; flex-wrap:wrap; align-items:center; }
  .grid { display:grid; gap:16px; margin-top:16px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:12px; padding:16px; }
  input, button { font:inherit; border-radius:8px; padding:7px 11px; border:1px solid var(--border); background:#0f172a; color:var(--text); }
  button { cursor:pointer; background:var(--accent); border-color:transparent; font-weight:500; }
  button.ghost { background:transparent; border-color:var(--border); }
  button.danger { background:rgba(239,68,68,.16); color:#fca5a5; border-color:rgba(239,68,68,.35); }
  table { width:100%; border-collapse:collapse; font-size:13px; }
  th, td { text-align:left; padding:8px 6px; border-bottom:1px solid var(--border); vertical-align:middle; }
  th { color:var(--muted); font-weight:600; font-size:12px; }
  .badge { display:inline-block; padding:2px 7px; border-radius:999px; font-size:11px; background:#1e293b; color:#cbd5e1; }
  .badge.ok { background:rgba(34,197,94,.18); color:#86efac; }
  .badge.bad { background:rgba(239,68,68,.18); color:#fca5a5; }
  .muted { color:var(--muted); font-size:12px; }
  .mono { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:12px; }
  #msg { margin:10px 0; font-size:13px; color:#93c5fd; }
  .hidden { display:none; }
</style>
</head>
<body>
<div class="wrap">
  <div class="row" style="justify-content:space-between">
    <div>
      <h1>Airhand Sidecar 极简管理后台</h1>
      <div class="muted">动态中继下发 · 在线设备与踢人 · 丢失设备会话吊销 · 审计日志</div>
    </div>
    <div id="topActions" class="row hidden">
      <span id="who" class="badge ok"></span>
      <button class="ghost" onclick="togglePwdBox()">修改密码</button>
      <button class="ghost" onclick="loadOverview()">刷新</button>
      <button class="danger" onclick="logout()">退出</button>
    </div>
  </div>
  <div id="msg"></div>

  <div id="pwdBox" class="card hidden" style="max-width:520px;margin-top:12px">
    <h2>修改当前管理员密码</h2>
    <div class="row">
      <input id="curPwd" type="password" placeholder="当前密码" autocomplete="current-password" style="flex:1">
      <input id="newPwd" type="password" placeholder="新密码（至少 6 位）" autocomplete="new-password" style="flex:1">
      <button onclick="changePwd()">保存</button>
      <button class="ghost" onclick="togglePwdBox()">取消</button>
    </div>
  </div>

  <div id="loginBox" class="card" style="max-width:420px;margin-top:20px">
    <h2>超级管理员登录</h2>
    <div class="grid" style="margin-top:0;gap:10px">
      <input id="u" placeholder="超管邮箱或手机号（默认 admin@airhand.local）" autocomplete="username">
      <input id="p" type="password" placeholder="密码" autocomplete="current-password">
      <button onclick="login()">登录后台</button>
    </div>
  </div>

  <div id="app" class="grid hidden">
    <div class="card">
      <h2>中继服务器配置（登录账号的客户端自动拉取同步）</h2>
      <div class="row" style="margin-bottom:12px">
        <input id="rName" placeholder="名称（如 liutian 主中继）" style="width:180px">
        <input id="rServer" placeholder="地址 host:port（如 relay.example.com:443）" style="flex:1;min-width:220px">
        <input id="rFp" placeholder="SHA-256 指纹（64 位十六进制，可留空）" style="flex:1;min-width:260px">
        <label class="muted"><input id="rPrimary" type="checkbox" checked> 主中继</label>
        <button onclick="saveRelay()">保存中继</button>
      </div>
      <table><thead><tr><th>名称</th><th>地址</th><th>证书指纹</th><th>角色</th><th>操作</th></tr></thead><tbody id="relaysBody"></tbody></table>
    </div>

    <div class="card">
      <h2>在线与绑定设备</h2>
      <table><thead><tr><th>设备</th><th>状态</th><th>控制码 / 中继</th><th>系统 / LAN</th><th>操作</th></tr></thead><tbody id="devicesBody"></tbody></table>
    </div>

    <div class="card">
      <h2>活跃登录会话（丢失设备一键吊销）</h2>
      <table><thead><tr><th>用户</th><th>终端标签</th><th>状态</th><th>签发时间</th><th>操作</th></tr></thead><tbody id="sessionsBody"></tbody></table>
    </div>

    <div class="card">
      <h2>最近审计日志</h2>
      <table><thead><tr><th>时间</th><th>用户</th><th>动作</th><th>目标</th><th>详情</th></tr></thead><tbody id="auditBody"></tbody></table>
    </div>
  </div>
</div>
<script>
const KEY = "airhand_admin_jwt";
let token = localStorage.getItem(KEY) || "";

function note(t, err) {
  const el = document.getElementById("msg");
  el.textContent = t || "";
  el.style.color = err ? "#fca5a5" : "#93c5fd";
}

async function api(method, path, body) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers["Authorization"] = "Bearer " + token;
  const res = await fetch(path, { method, headers, body: body ? JSON.stringify(body) : undefined });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || ("HTTP " + res.status));
  return data;
}

function fmtTime(v) {
  if (!v) return "-";
  const ms = v > 1e12 ? v : v * 1000;
  return new Date(ms).toLocaleString();
}

function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c]));
}

async function login() {
  try {
    const username = document.getElementById("u").value.trim();
    const password = document.getElementById("p").value;
    const r = await api("POST", "/api/v1/auth/login", { username, password, deviceLabel: "Admin Web" });
    token = r.token;
    localStorage.setItem(KEY, token);
    note("登录成功");
    await loadOverview();
  } catch (e) { note(e.message, true); }
}

async function logout() {
  try { await api("POST", "/api/v1/auth/logout"); } catch {}
  token = "";
  localStorage.removeItem(KEY);
  document.getElementById("app").classList.add("hidden");
  document.getElementById("topActions").classList.add("hidden");
  document.getElementById("loginBox").classList.remove("hidden");
  note("已退出");
}

async function loadOverview() {
  try {
    const d = await api("GET", "/api/v1/admin/overview");
    document.getElementById("loginBox").classList.add("hidden");
    document.getElementById("app").classList.remove("hidden");
    document.getElementById("topActions").classList.remove("hidden");
    document.getElementById("who").textContent = "超管 " + d.adminUser;

    document.getElementById("relaysBody").innerHTML = d.relays.map((r) => `
      <tr>
        <td>${esc(r.name || "-")}</td>
        <td class="mono">${esc(r.server)}</td>
        <td class="mono">${esc(r.fingerprint ? r.fingerprint.slice(0,16) + "…" : "TOFU")}</td>
        <td>${r.isPrimary ? '<span class="badge ok">主中继</span>' : '<span class="badge">备用</span>'}</td>
        <td><button class="danger" onclick="delRelay(${r.id})">删除</button></td>
      </tr>`).join("") || '<tr><td colspan="5" class="muted">暂无中继记录</td></tr>';

    document.getElementById("devicesBody").innerHTML = d.devices.map((x) => `
      <tr>
        <td><strong>${esc(x.alias || x.name)}</strong><div class="muted">${esc(x.groupName || "")}</div></td>
        <td><span class="badge ${x.online ? "ok" : ""}">${x.online ? "在线" : "离线"}</span> ${x.locked ? '<span class="badge">锁屏</span>' : ""}</td>
        <td class="mono">${esc(x.controlCode || "-")}<div class="muted">${esc(x.relayServer)}</div></td>
        <td>${esc(x.os || x.platform)}<div class="muted mono">${esc((x.lanAddrs||[]).join(", "))}</div></td>
        <td><button class="danger" onclick="kickDev('${esc(x.id)}')">踢下线</button></td>
      </tr>`).join("") || '<tr><td colspan="5" class="muted">暂无设备</td></tr>';

    document.getElementById("sessionsBody").innerHTML = d.sessions.map((s) => `
      <tr>
        <td>@${esc(s.username)}</td>
        <td>${esc(s.deviceLabel || "-")}</td>
        <td><span class="badge ${s.revoked ? "bad" : "ok"}">${s.revoked ? "已吊销" : "有效"}</span></td>
        <td class="muted">${fmtTime(s.createdAt)}</td>
        <td>
          ${s.revoked ? "-" : `<button class="danger" onclick="revokeOne('${esc(s.jti)}')">吊销此端</button>`}
          <button class="ghost" onclick="revokeAll(${s.userId})">该用户全踢</button>
        </td>
      </tr>`).join("");

    document.getElementById("auditBody").innerHTML = d.audit.map((a) => `
      <tr>
        <td class="muted">${fmtTime(a.createdAt)}</td>
        <td>${esc(a.username || "-")}</td>
        <td class="mono">${esc(a.action)}</td>
        <td class="mono">${esc(a.target)}</td>
        <td class="muted">${esc(a.detail)}</td>
      </tr>`).join("");
  } catch (e) {
    note(e.message, true);
    if (String(e.message).includes("401") || String(e.message).includes("403")) {
      document.getElementById("loginBox").classList.remove("hidden");
      document.getElementById("app").classList.add("hidden");
    }
  }
}

async function saveRelay() {
  try {
    await api("POST", "/api/v1/admin/relays", {
      name: document.getElementById("rName").value || "中继服务器",
      server: document.getElementById("rServer").value,
      fingerprint: document.getElementById("rFp").value,
      isPrimary: document.getElementById("rPrimary").checked
    });
    note("中继已保存，客户端下次同步即生效");
    await loadOverview();
  } catch (e) { note(e.message, true); }
}

async function delRelay(id) {
  try { await api("DELETE", "/api/v1/admin/relays/" + id); note("已删除中继"); await loadOverview(); } catch (e) { note(e.message, true); }
}
async function kickDev(id) {
  try { await api("POST", "/api/v1/admin/devices/" + encodeURIComponent(id) + "/kick"); note("已下发踢下线指令"); await loadOverview(); } catch (e) { note(e.message, true); }
}
async function revokeOne(jti) {
  try { await api("POST", "/api/v1/admin/sessions/" + encodeURIComponent(jti) + "/revoke"); note("已吊销该设备会话"); await loadOverview(); } catch (e) { note(e.message, true); }
}
async function revokeAll(uid) {
  try { await api("POST", "/api/v1/admin/users/" + uid + "/revoke-all"); note("已吊销该用户所有会话"); await loadOverview(); } catch (e) { note(e.message, true); }
}
function togglePwdBox() {
  document.getElementById("pwdBox").classList.toggle("hidden");
}
async function changePwd() {
  try {
    const currentPassword = document.getElementById("curPwd").value;
    const newPassword = document.getElementById("newPwd").value;
    await api("POST", "/api/v1/auth/password", { currentPassword, newPassword });
    document.getElementById("curPwd").value = "";
    document.getElementById("newPwd").value = "";
    document.getElementById("pwdBox").classList.add("hidden");
    note("密码修改成功");
  } catch (e) { note(e.message, true); }
}

if (token) loadOverview();
</script>
</body>
</html>
"##;
