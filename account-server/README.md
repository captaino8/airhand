# Airhand Account Sidecar (`airhand-account-server`)

独立的账号、设备目录、在线心跳、动态中继配置、`/admin` 极简管理后台、一次性访客协助码与跨网段 WoL 调度服务，**完全不修改官方 `airhand-server` 镜像**。

## 443 端口双栈共存部署（推荐）

- **`airhand-server`** 走 **UDP 443**（或保留 UDP 4433，使用原有固定自签证书，指纹永久不变）。
- **`airhand-account-server`** 走 **TCP 443**（原生 HTTPS，直接复用宿主机 Let's Encrypt 证书，客户端填写 `https://<your-server-ip>`，后台打开 `https://<your-server-ip>/admin`）。
- 两者一个 UDP、一个 TCP，在同一台服务器上**完全不冲突**。
- 注意不要占用 **TCP 80**（如果宿主机使用 `certbot --standalone` 自动续期 IP 证书）。

### 启动步骤

1. 在云服务器安全组放行 **TCP 443**（以及如果中转改用 443，放行 **UDP 443**）。
2. 在同目录新建 `.env`（不要提交到 Git）：

```env
ACCOUNT_INVITE_CODE=你的私人邀请码
ACCOUNT_DEFAULT_RELAY=<your-server-ip>:443
ACCOUNT_DEFAULT_RELAY_FP=<64-hex-sha256-fingerprint>
```

3. 启动 Sidecar 容器：

```bash
docker compose -f account-server/docker-compose.sidecar.yml up -d
```

4. 如果宿主机使用 `airhand-cert-renew` 自动续期 IP 证书，把脚本里检测的端口从 `127.0.0.1:8080` 改为 `127.0.0.1:443`，重启目标改为 `airhand-account-server` 即可。
5. 注册完自己的账号后，把 `ACCOUNT_ALLOW_REGISTER=false` 写入 `.env` 并重新 `up -d` 关闭公开注册。

### 纯 HTTP / 反向代理模式

如果前方已有 Nginx / Caddy 负责 TLS，只需把 `ACCOUNT_TLS_CERT` 与 `ACCOUNT_TLS_KEY` 置空，并设置 `ACCOUNT_LISTEN=0.0.0.0:4434` 即可回退到纯 HTTP 模式。

## 零知识安全边界

- 本服务**绝不接收或存储**任何被控端系统锁屏密码（密码只加密存在控制端本机 Keychain / DPAPI，经 Noise E2E 验公钥后直发被控端内存并立即清零）。
- 仅保存：账号凭据（PBKDF2-HMAC-SHA256 10万轮）、设备公开元数据（控制码、Noise 公钥、主机名/备注/分组、在线心跳、MAC/LAN 地址、非敏感画质偏好）、中继配置、审计日志、一次性访客协助码与 WoL 唤醒任务队列。
