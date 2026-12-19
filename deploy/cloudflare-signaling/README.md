# SRA 纯 Cloudflare 免费信令打洞服务（Workers + SQLite Durable Objects）

本目录提供 **零 VPS 服务器、零流量中继、100% 适配 Cloudflare 免费套餐（Free Plan）** 的 SRA WebSocket 打洞协调服务：

- **只做信令，不中转流量**：视频、音频、输入与剪贴板数据 100% 走双端打洞后的裸 UDP QUIC（端到端 Ed25519 TLS 1.3 证书钉扎加密），0 字节媒体流量经过 Cloudflare。
- **免费版原生兼容 + 休眠零计费**：采用 `new_sqlite_classes` SQLite Durable Objects 与 **WebSocket Hibernation**（`acceptWebSocket` + `setWebSocketAutoResponse`），被控端在线待机期间 Durable Object 自动休眠，心跳在 Cloudflare 边缘直接响应，不消耗计算时长。
- **防抢注与零信任验签**：纯原生 WebCrypto `Ed25519` 校验 `SHA-256(pubkey) == DeviceID`，任何人无法伪造或抢注你的 Host Device ID；可选配 `SIGNALING_TOKEN` 边缘访问口令。
- **可完全脱离 Tailscale 独立工作，也可并存竞速**：无需安装任何虚拟网卡即可异地直连与开机/重启自动重连；被控端自动启用 **NAT-PMP / PCP + UPnP IGD（含国内路由器 `WANPPPConnection`）自动端口映射**，连接时并行竞速 **局域网 / UPnP 映射公网 IPv4 / 原生公网 IPv6 / Cloudflare STUN 双向 UDP 打洞 / Tailscale（可选）**，谁最快用谁。

---

## 3 步部署指南

### 1. 安装依赖并登录 Cloudflare

```bash
cd deploy/cloudflare-signaling
npm install
npx wrangler login
```

### 2.（推荐）绑定自定义子域名

> 中国大陆网络访问建议在 Cloudflare 托管域名下绑定自定义子域名（`*.workers.dev` 在部分运营商网络下可能无法直连）。

打开 [`wrangler.jsonc`](./wrangler.jsonc)，按需添加 `routes`：

```jsonc
  "routes": [
    { "pattern": "signal.yourdomain.com", "custom_domain": true }
  ],
```

（可选）设置私有访问口令，防止他人共用你的信令节点：

```bash
npx wrangler secret put SIGNALING_TOKEN
```

### 3. 一键部署

```bash
npm run deploy
```

验证部署成功：

```bash
curl https://signal.yourdomain.com/health
# {"status":"ok","service":"sra-cloudflare-signaling"}
```

---

## 在两台 Mac 的 SRA 中启用

1. 打开 **SRA › 设置 › 网络 (Network)**。
2. 展开 **Cloudflare Hole-Punch Signaling**，填入部署好的地址（如 `https://signal.yourdomain.com`）以及可选的访问口令（若设置了 `SIGNALING_TOKEN`），点击 **Save Signaling**。
3. 被控端（Host）状态显示 **Connected** 后：
   - **零输入自动发现（推荐）**：同一 Worker 下的在线 Mac 会自动出现在控制端左侧列表与主界面中，直接点击 **`Pair`** 并在双端核对 6 位动态验证码即可完成配对，**无需复制粘贴 64 位 Device ID**。
   - **8 位短配对码连接**：也可以在右上角 **`Connect to Mac…`** 中一键选择在线主机，或仅输入被控端的 **8 位短配对码**（如 `A1B2-C3D4`）直接跨网打洞直连。
