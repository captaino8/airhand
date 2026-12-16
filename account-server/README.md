# Airhand Account Sidecar (`airhand-account-server`)

独立的账号、设备目录、在线心跳、一次性访客协助码与跨网段 WoL 调度服务，**完全不修改官方 `airhand-server`（4433/udp）镜像**。

## 在 `liutian` Docker 服务器上部署

1. 在服务器上放行 `4434/tcp`（推荐在前方套一层 Nginx / Caddy HTTPS 反代，客户端填写 `https://your-domain` 或 `http://relay.example.com:4434`）。
2. 启动 Sidecar 容器（与你现有的 `airhand-server` 容器互不影响）：

```bash
export ACCOUNT_INVITE_CODE="你的私人邀请码"
docker compose -f account-server/docker-compose.sidecar.yml up -d --build
```

3. 注册完自己的账号后，可在环境变量中把 `ACCOUNT_ALLOW_REGISTER=false` 并 `up -d` 关闭公开注册。

## 零知识安全边界

- 本服务**绝不接收或存储**任何被控端系统锁屏密码（密码只加密存在控制端本机 Keychain / DPAPI，经 Noise E2E 验公钥后直发被控端内存并立即清零）。
- 仅保存：账号凭据（PBKDF2-HMAC-SHA256 10万轮）、设备公开元数据（控制码、Noise 公钥、主机名/备注/分组、在线心跳、MAC/LAN 地址、非敏感画质偏好）、一次性访客协助码与 WoL 唤醒任务队列。
