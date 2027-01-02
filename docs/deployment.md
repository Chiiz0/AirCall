# AirCall 部署、双节点集群与运维手册

本文档涵盖 `cellbridge-server` 自托管单节点部署、境内外（CN ↔ Global）双节点双活联邦组网、TLS 证书与反向代理配置、设备配对与吊销运维，以及完整的 CLI 子命令与环境变量参考。

---

## 1. 服务器与防火墙要求

AirCall 服务端可部署在云服务器或家庭主机上。两台手机都需要能访问中继，家庭宽带用户还需确认公网地址和端口转发。

请在云厂商安全组与系统防火墙（`ufw` / `nftables` / `iptables`）放行以下端口：

| 端口 | 协议 | 必需性 | 说明 |
| :--- | :--- | :--- | :--- |
| `8443` | `TCP` | **必需** | TLS 1.3 信令面（`/ws`）、集群互联（`/ws/peer`）、OTA 配对（`/api/v1/enroll`）、健康探测（`/healthz`）及 WebRTC **ICE-TCP** 单端口语音回退 |
| `3479` | `UDP` | **强烈推荐** | WebRTC `ICEUDPMux` 单端口 UDP 语音媒体面（最低延迟首选路径） |
| `3478` | `UDP` | **推荐** | 内置 `pion/turn` STUN/TURN 控制端口 |
| `49152-49252` | `UDP` | **推荐** | 内置 `pion/turn` 对称 NAT 穿透中继端口段（可通过环境变量收窄范围） |
| `3480` | `UDP` | **双节点推荐** | [QUIC DATAGRAM 节点间语音](#quic-节点间语音)，默认首选，仅向对端节点的 IPv4 地址放行。单节点无需开放 |

> **提示**：务必将 `CELLBRIDGE_PUBLIC_IP`（或 `--public-ip`）设置为服务器真实的**公网 IPv4 地址**，否则下发给手机的 WebRTC ICE 候选地址将变为 `127.0.0.1`，导致外网通话无法建立媒体流。

---

## 2. 单节点部署方式

### 2.1 用 Docker Compose 从源码启动

将示例 IP 换成服务器公网 IPv4。仓库中的 [Compose 配置](../docker-compose.yml) 会将证书、配对状态和历史记录保存在 `cellbridge_data` 卷中。

```bash
git clone https://github.com/Chiiz0/AirCall.git
cd AirCall
export CELLBRIDGE_PUBLIC_IP=203.0.113.10
docker compose up -d --build
docker compose logs --no-log-prefix cellbridge-server
```

首次启动时，日志中的配对码有效期为 24 小时，安卓与 iPhone 各可使用一次。请妥善保管二维码、链接和日志。补发配对码可运行 `docker compose exec cellbridge-server /usr/local/bin/cellbridge-server enroll`，默认有效期为 30 分钟。

建议把 `CELLBRIDGE_PUBLIC_IP` 写入仓库根目录的本地 `.env`。如有域名，另设 `CELLBRIDGE_PUBLIC_HOST=bridge.example.com` 并替换为已解析的域名。锁屏来电和短信推送需另行完成[第 6 节](#6-苹果推送服务配置二选一)的配置。

### 2.2 Linux 一键安装脚本

[`server/deploy/install.sh`](../server/deploy/install.sh) 会自动探测公网 IPv4，在 `/opt/cellbridge` 生成 `.env` 与 `docker-compose.yml`，等待 `/healthz` 就绪后直接打印 30 分钟有效的配对二维码：

```bash
curl -fsSL https://raw.githubusercontent.com/Chiiz0/AirCall/main/server/deploy/install.sh | sudo bash
```

支持通过环境变量自定义安装目录与域名：

```bash
curl -fsSL https://raw.githubusercontent.com/Chiiz0/AirCall/main/server/deploy/install.sh \
  | sudo CELLBRIDGE_INSTALL_DIR=/opt/cellbridge \
         CELLBRIDGE_PUBLIC_HOST=bridge.example.com \
         bash
```

### 2.3 原生二进制 + `systemd` 沙箱服务部署

适合不使用 Docker 的轻量 VPS 或嵌入式 Linux 主机（参考 [`server/deploy/cellbridge-server.service`](../server/deploy/cellbridge-server.service)）：

```bash
# 1. 创建专用低权限系统用户与数据目录
sudo useradd --system --home-dir /opt/cellbridge --shell /usr/sbin/nologin cellbridge
sudo mkdir -p /opt/cellbridge/data
sudo chown -R cellbridge:cellbridge /opt/cellbridge

# 2. 安装编译好的二进制或从 GitHub Releases 下载对应架构二进制
sudo install -m 0755 cellbridge-server-linux-amd64 /usr/local/bin/cellbridge-server

# 3. 写入环境变量配置
sudo tee /opt/cellbridge/.env >/dev/null <<'EOF'
CELLBRIDGE_PUBLIC_IP=203.0.113.10
CELLBRIDGE_PUBLIC_HOST=bridge.example.com
EOF
sudo chmod 0600 /opt/cellbridge/.env
sudo chown cellbridge:cellbridge /opt/cellbridge/.env

# 4. 安装并启动启用了 ProtectSystem=strict 的 systemd 单元
sudo cp server/deploy/cellbridge-server.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now cellbridge-server
sudo journalctl -u cellbridge-server -f
```

---

## 3. TLS 证书、Let's Encrypt 双 CA 与反向代理说明

### 3.1 默认内置 Root CA 与 45 天叶子证书自动续期
默认 `--auto-init=true` 模式下：
- 服务端自动维护长期有效的私有 ECDSA P-256 Root CA（`ca.crt`）以及短周期 TLS 1.3 服务端叶子证书（`server.crt`）。
- 后台每 12 小时巡检一次叶子证书有效期与 SAN 列表（`ensureServerLeafCompliant`），自动在到期前静默轮换符合 Apple SC-081v3 45 天上限规范的新叶子证书。由于签发根 `ca.crt` 不变，已配对的 iOS 与 Android 设备**永远无需重新配对**。

### 3.2 使用 Let's Encrypt / ACME 公网证书（双 CA 模式）
如果你希望对外呈现受浏览器与操作系统原生信任的 Let's Encrypt 域名证书，同时保留安卓端设备级 mTLS 双向认证：
1. 先启动一次服务（或执行 `cellbridge-server keygen`）生成内部客户端 CA（`ca.crt` + `ca.key`）与密钥。
2. 将 `--tls-cert` / `CELLBRIDGE_TLS_CERT` 与 `--tls-key` / `CELLBRIDGE_TLS_KEY` 指向你的 Let's Encrypt `fullchain.pem` 与 `privkey.pem`。
3. 同时将 `--tls-client-ca` / `CELLBRIDGE_TLS_CLIENT_CA` 与 `--ca-key` / `CELLBRIDGE_CA_KEY` 指向内部 `ca.crt` 与 `ca.key`。
4. iOS 与 Android 端在配对和重连时均支持「公网系统根证书链 + 锚定私有 CA」双 CA 验证，既能通过标准公网 TLS 握手，又能继续签发和校验每台安卓手机独立的 mTLS 客户端证书。

### 3.3 前置反向代理或 WireGuard / Tailscale 内网部署
- **重要安全提示**：启用 TLS 与客户端 CA 时（默认部署即是），服务端**强制要求安卓端出示配对签发的 mTLS 客户端证书**。
- 若你在 `cellbridge-server` 前置了会终止 TLS 的七层反向代理（如 Nginx / Caddy / Cloudflare Tunnel），反向代理无法直接透传客户端 TLS 证书握手（且会丢失 `:8443` 上的单端口 WebRTC ICE-TCP 分流能力）：
  - 推荐做法是使用四层 TCP SNI 透传（如 Nginx `stream` 模块），保留端到端 mTLS 与 ICE-TCP。
  - 若确需在反向代理终止 TLS，需显式设置 `CELLBRIDGE_REQUIRE_ANDROID_MTLS=false` 并配置 `CELLBRIDGE_TRUSTED_PROXIES=<反代IP或CIDR>`。此后新配对的安卓手机会改用每台独立签发、可单独吊销的 HMAC 设备令牌；但请勿泄露 `CELLBRIDGE_ANDROID_TOKEN` 主密钥。
- 若完全运行在 WireGuard / Tailscale 加密虚拟局域网内，可显式开启 `--insecure-ws`（`CELLBRIDGE_INSECURE_WS=true`）。

---

## 4. 境内外（CN ↔ Global）双节点联邦集群组网

国内节点（`cn`）和国际节点（`global`）对等，均可接受客户端连接。下面以从国内节点导出信任包、在国际节点导入为例，无需外部数据库。

### 步骤 1　在国内节点导出集群信任包

国内节点启动后，导出包含共享 Root CA、Ed25519 密钥与 `AES-256-GCM` 推送密钥的信任包。

```bash
docker exec cellbridge-server cellbridge-server cluster export \
  --data-dir /data \
  --origin-host cn.example.com:8443 \
  > cluster-bundle.json
chmod 0600 cluster-bundle.json
```

> `cluster-bundle.json` **含集群根私钥与端到端加密密钥**。请通过 `scp` 等加密通道传输至国际节点，完成初始化后及时删除临时文件。

### 步骤 2　在国际节点导入信任包

在国际节点执行 `cluster join`，基于同一 Root CA 签发该节点的 TLS 服务端证书与集群互联专用 `peer-node.crt`。

```bash
# 若使用宿主机二进制：
cellbridge-server cluster join \
  --bundle ./cluster-bundle.json \
  --data-dir /opt/cellbridge/data \
  --node-id global \
  --public-ip 198.51.100.20 \
  --public-host global.example.com

# 或使用 Docker 一次性容器初始化 cellbridge_data 卷：
docker run --rm \
  -v "$(pwd)/cluster-bundle.json:/tmp/cluster-bundle.json:ro" \
  -v cellbridge_data:/data \
  ghcr.io/chiiz0/cellbridge-server:latest \
  cluster join \
  --bundle /tmp/cluster-bundle.json \
  --data-dir /data \
  --node-id global \
  --public-ip 198.51.100.20 \
  --public-host global.example.com

shred -u cluster-bundle.json 2>/dev/null || rm -f cluster-bundle.json
```

### 步骤 3　配置互联环境变量并启动两个节点

- **国内节点（`cn`）环境变量**
  ```env
  CELLBRIDGE_NODE_ID=cn
  CELLBRIDGE_NODE_REGION=cn
  CELLBRIDGE_PUBLIC_IP=203.0.113.10
  CELLBRIDGE_PUBLIC_HOST=cn.example.com
  CELLBRIDGE_ALT_PUBLIC_HOST=global.example.com:8443
  ```
- **国际节点（`global`）环境变量**
  ```env
  CELLBRIDGE_NODE_ID=global
  CELLBRIDGE_NODE_REGION=global
  CELLBRIDGE_PUBLIC_IP=198.51.100.20
  CELLBRIDGE_PUBLIC_HOST=global.example.com
  CELLBRIDGE_ALT_PUBLIC_HOST=cn.example.com:8443
  CELLBRIDGE_PEER_URL=wss://cn.example.com:8443/ws/peer
  ```
  > 任一节点配置 `CELLBRIDGE_PEER_URL` 即可发起连接。两端互指时会自动去重。国际节点配置 `CELLBRIDGE_PUSH_RELAY_URL` 或 `.p8` 直连后，国内节点可委托它发送来电与短信的 APNs 推送。

### 步骤 4　签发双节点配对码并在 iPhone 上选择连接方式

```bash
docker exec cellbridge-server /usr/local/bin/cellbridge-server enroll \
  --data-dir /data \
  --host cn.example.com \
  --alt-host global.example.com:8443
```

扫码配对后，在 iPhone 的 **「网关 → 中继节点 → 连接方式」** 中选择节点。通话期间不能手动切换。自建节点无法识别地区时显示地址。

| 选路策略 | 冷启动与断线重连行为 |
| :--- | :--- |
| **自动优选（默认）** | 配置两个不同节点时，并发探测 `/healthz` 并按延迟选路。通话中断线后优先重试持有媒体会话的节点。 |
| **国内节点** | 只连接国内节点，跳过测速和自动切换。 |
| **国际节点** | 只连接国际节点，跳过测速和自动切换。 |

已配对且未通话时，打开「网关」页会通过独立的 HTTPS 请求向 `https://ezip.net.cn/api/ip` 查询 iPhone 的出口 IP 和地区，可手动刷新。即使固定了节点，页面也会查询。结果仅供参考，不会切换节点，查询失败不影响连接。请求不携带配对信息，App 不持久化出口 IP。

### QUIC 节点间语音

双节点默认优先使用 QUIC DATAGRAM。服务端仅在建立双向认证的 `wss://…/ws/peer` 连接后才尝试监听 `0.0.0.0:3480`。单节点不占用此端口。WSS 继续承载信令和状态同步，并在 QUIC 未就绪或路径异常时承载语音。手机无需修改配置或重新配对。

1. 在两个节点的安全组和主机防火墙分别放行 UDP `3480`，入站来源仅限另一节点的 IPv4 地址。按上例，国内允许 `198.51.100.20/32`，国际允许 `203.0.113.10/32`。若出站受限，也需允许发往对端该端口的流量。
2. 使用默认端口无需设置变量。若默认端口与本机 WebRTC、TURN 监听或 TURN 中继端口段冲突，服务会记录告警并保留 WSS 语音。可改用独立端口，例如设置 `CELLBRIDGE_PEER_QUIC_LISTEN=0.0.0.0:3481` 或 `--peer-quic-listen 0.0.0.0:3481`，并相应调整防火墙和端口映射。显式指定的端口与上述配置冲突时启动会报错。`127.0.0.1:0` 仅适合本地测试。
3. Compose 模板默认不发布节点间 UDP 端口。限制入站来源后，在两端 `cellbridge-server` 服务的 `ports` 列表中取消 `- "3480:3480/udp"` 的注释，保留原有端口。也可将以下内容保存为 `compose.quic.yaml`，使用覆盖文件添加映射。

   ```yaml
   services:
     cellbridge-server:
       ports:
         - "3480:3480/udp"
   ```

4. 在没有通话时逐台执行 `docker compose up -d` 或 `sudo systemctl restart cellbridge-server`。若使用上面的覆盖文件，执行 `docker compose -f docker-compose.yml -f compose.quic.yaml up -d`。两端重新互联后，检查各自的 `/healthz`。

   ```bash
   curl -fsSk https://127.0.0.1:8443/healthz | jq \
     '{peer_connected, peer_audio_transport, peer_quic_state, peer_quic_reason, peer_quic_rtt_ms, peer_quic_fallbacks, peer_rtt_ms}'
   ```

先确认两端 `peer_connected` 均为 `true`。`peer_audio_transport` 为 `quic` 时，节点已选用 QUIC DATAGRAM。为 `wss` 时，语音仍通过 WebSocket 传输。`peer_quic_state` 和 `peer_quic_fallbacks` 分别表示 QUIC 状态和本次节点连接中的回退次数。`peer_quic_rtt_ms` 是 QUIC 探测往返时间，`peer_rtt_ms` 仍测量 WSS。没有有效采样时，对应的延迟字段可能缺失。

若始终使用 WSS，请查看 `peer_quic_reason` 提供的原因，并确认两端均支持并已启用 QUIC。UDP 目标使用 WSS 直连对端的 IPv4 地址和对端声明的监听端口。使用 NAT 或容器时，请确保该地址可达，入站映射与出站源端口都保留本机配置的 UDP 端口号。仅转发 TCP 的代理无法代为转发 QUIC。

如需仅用 WSS，在两端设置 `CELLBRIDGE_PEER_QUIC_LISTEN=off` 或 `--peer-quic-listen off`，删除该 UDP 端口映射并逐台重启，随后撤销该端口的防火墙规则。清空变量或移除该参数会恢复默认的 QUIC 优先策略。

在 systemd 部署的节点上，可从仓库根目录运行 `sudo install -m 0755 server/deploy/peer-audio-report.py /usr/local/bin/cellbridge-peer-audio-report`，然后通过 `sudo cellbridge-peer-audio-report --since '7 days ago'` 汇总本机的切换原因、QUIC 就绪时长、探测延迟和语音序号缺口。统计口径、时间范围及管道用法见[跨节点音频周期评估](peer-audio-report.md)。

---

## 5. 设备生命周期运维

```bash
# 1. 生成新的临时配对码（默认 30 分钟有效，可通过 --ttl-min 调整）：
cellbridge-server enroll --data-dir /data --host bridge.example.com --ttl-min 30

# 2. 查看所有已配对设备的 ID、角色 (android/ios)、认证模式 (mtls/jwt/device_token)、在线 IP 与最后活跃时间：
cellbridge-server devices list --data-dir /data

# 3. 吊销指定设备（写入 revoked_credentials 黑名单、清空推送 Token，在线长连接与通话在约 2 秒内强制切断）：
cellbridge-server devices revoke <device_id> --data-dir /data

# 4. 恢复误吊销的设备访问权限：
cellbridge-server devices unrevoke <device_id> --data-dir /data
```

---

## 6. 苹果推送服务配置（二选一）

单节点默认关闭推送。在中继的 `/healthz` 响应中查看 `push_mode`。未配置时为 `disabled`，直连为 `direct_p8`，使用推送中继为 `zero_knowledge_relay`。该字段只反映配置状态，实际送达需在配对的 iPhone 上锁屏验证。

### 模式 A　使用兼容的推送中继

确认服务方能为你的应用签名、Bundle ID 和 APNs 环境发送推送。将示例地址替换成实际服务地址，写入 `.env` 后重新运行 `docker compose up -d --build`。

```env
CELLBRIDGE_PUSH_RELAY_URL=https://push.example.com
```

如需为团队自行部署推送服务，在可连接 APNs 的主机上用自己的密钥和主应用 Bundle ID 启动转发进程，并为外部访问配置 HTTPS。

```bash
cellbridge-server push-relay \
  --listen :8444 \
  --apns-p8 /etc/cellbridge/AuthKey_XXXXXXXXXX.p8 \
  --apns-key-id XXXXXXXXXX \
  --apns-team-id YYYYYYYYYY \
  --apns-bundle-id com.cellbridge.ios \
  --rate-per-ip 60 \
  --rate-per-token 20
```

### 模式 B　使用自己的 Apple Developer 密钥直连 APNs

将下方的文件路径、Key ID、Team ID 和主应用 Bundle ID 替换为自己的值。密钥放在仓库外，仅授权服务进程读取。使用二进制或 systemd 运行时，直接给服务设置这四个环境变量，`CELLBRIDGE_APNS_P8_PATH` 指向主机上的密钥文件。

使用仓库中的 Docker Compose 时，需将密钥挂载到容器内，并显式传入环境变量。确认容器用户（默认 UID 65532）可读取密钥。在仓库根目录新建 `compose.apns.yaml`。

```yaml
services:
  cellbridge-server:
    environment:
      CELLBRIDGE_APNS_P8_PATH: /run/secrets/apns.p8
      CELLBRIDGE_APNS_KEY_ID: "XXXXXXXXXX"
      CELLBRIDGE_APNS_TEAM_ID: "YYYYYYYYYY"
      CELLBRIDGE_APNS_BUNDLE_ID: com.yourname.aircall
    volumes:
      - /etc/aircall/AuthKey_XXXXXXXXXX.p8:/run/secrets/apns.p8:ro
```

确认已设置 `CELLBRIDGE_PUBLIC_IP` 并清空 `CELLBRIDGE_PUSH_RELAY_URL`。之后每次重建容器时都带上这两个配置文件。

```bash
docker compose -f docker-compose.yml -f compose.apns.yaml up -d --build
```

---

## 7. CLI 子命令与环境变量完整参考

### 7.1 CLI 子命令一览

| 命令 | 用途说明 |
| :--- | :--- |
| `cellbridge-server [flags]` | 启动核心信令、WebRTC 媒体转发、内置 TURN 与推送服务 |
| `cellbridge-server enroll` | 生成一次性 OTA 配对码、`cellbridge://enroll` 链接与终端 UTF-8 二维码 |
| `cellbridge-server devices <list\|revoke\|unrevoke>` | 审计、即时吊销或恢复已配对的 Android / iOS 设备 |
| `cellbridge-server cluster <export\|join>` | 导出共享信任包或初始化对端节点 |
| `cellbridge-server push-relay` | 以 100% 无状态零知识盲签代理模式运行 App Store APNs 转发服务 |
| `cellbridge-server healthcheck` | 供 Docker `HEALTHCHECK` 与安装脚本调用的本机 `/healthz` 探针 |
| `cellbridge-server keygen` | 离线预生成静态 PKI 证书、ADB 配对包 `android-provision.json` 与 iOS 配对链接 |
| `cellbridge-server token` | 使用离线 `ios-ed25519.key` 手工签发指定天数的 iOS Ed25519 JWT |

### 7.2 核心服务端环境变量与启动参数表

| 环境变量 | CLI 参数 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `CELLBRIDGE_DATA_DIR` | `--data-dir` | `./data` | 持久化根目录（存放 `cellbridge.sqlite` 与 `certs/`） |
| `CELLBRIDGE_AUTO_INIT` | `--auto-init` | `true` | 未指定 `--tls-cert` 时自动生成全套 PKI 与 E2EE 密钥 |
| `CELLBRIDGE_LISTEN` | `--listen` | `:8443` | 单端口 TLS 1.3 HTTPS/WSS + WebRTC ICE-TCP 监听地址 |
| `CELLBRIDGE_DB_PATH` | `--db` | `<data-dir>/cellbridge.sqlite` | SQLite (WAL) 数据库文件路径 |
| `CELLBRIDGE_PUBLIC_IP` | `--public-ip` | `127.0.0.1` | **生产必配**：用于 WebRTC ICE 与 TURN 的服务器公网 IPv4 |
| `CELLBRIDGE_PUBLIC_HOST` | `--public-host` | 空 | 可选公网域名（用于配对二维码、WSS 与 TURN URL） |
| `CELLBRIDGE_RTC_UDP_LISTEN` | `--rtc-udp-listen` | `0.0.0.0:3479` | Pion WebRTC 单端口 `ICEUDPMux` UDP 监听地址 |
| `CELLBRIDGE_TURN_LISTEN` | `--turn-listen` | `0.0.0.0:3478` | 内置 `pion/turn` UDP 监听地址 |
| `CELLBRIDGE_TURN_MIN_PORT` | `--turn-min-port` | `49152` | TURN 中继最小 UDP 端口 |
| `CELLBRIDGE_TURN_MAX_PORT` | `--turn-max-port` | `49252` | TURN 中继最大 UDP 端口 |
| `CELLBRIDGE_TURN_SECRET` | `--turn-secret` | 自动生成 | 动态 TURN 短期凭证的 HMAC 密钥 |
| `CELLBRIDGE_TLS_CERT` | `--tls-cert` | `<certs>/server.crt` | 服务端 TLS 1.3 证书 PEM 路径 |
| `CELLBRIDGE_TLS_KEY` | `--tls-key` | `<certs>/server.key` | 服务端 TLS 1.3 私钥 PEM 路径 |
| `CELLBRIDGE_TLS_CLIENT_CA` | `--tls-client-ca` | `<certs>/ca.crt` | 校验安卓 mTLS 与集群 Peer 的根证书 PEM |
| `CELLBRIDGE_CA_KEY` | `--ca-key` | `<certs>/ca.key` | 用于 `/api/v1/enroll` 动态签发安卓证书的 CA 私钥 |
| `CELLBRIDGE_REQUIRE_ANDROID_MTLS` | `--require-android-mtls` | 启用 TLS+CA 时默认 `true` | 是否强制安卓端出示 mTLS 客户端证书 |
| `CELLBRIDGE_INSECURE_WS` | `--insecure-ws` | `false` | 允许明文 WS（仅限 WireGuard / Tailscale 隧道内使用） |
| `CELLBRIDGE_TRUSTED_PROXIES` | `--trusted-proxies` | 空 | 逗号分隔的可信反向代理 IP/CIDR（用于读取真实客户端 IP 限流） |
| `CELLBRIDGE_PUSH_RELAY_URL` | `--push-relay-url` | 空 | 零知识盲转发推送网关 URL（如 `https://push.example.com`） |
| `CELLBRIDGE_SMS_AES_KEY_B64` | `--sms-aes-key-b64` | 自动生成 | Base64 编码的 32 字节 `AES-256-GCM` 端到端推送密钥 |
| `CELLBRIDGE_APNS_P8_PATH` | `--apns-p8` | 空 | 直连模式下的 Apple APNs `.p8` 私钥路径 |
| `CELLBRIDGE_APNS_KEY_ID` | `--apns-key-id` | 空 | Apple 10 位 APNs Key ID |
| `CELLBRIDGE_APNS_TEAM_ID` | `--apns-team-id` | 空 | Apple 10 位 Developer Team ID |
| `CELLBRIDGE_APNS_BUNDLE_ID` | `--apns-bundle-id` | `com.cellbridge.ios` | 目标 iOS 客户端 Bundle ID |
| `CELLBRIDGE_APNS_SANDBOX` | `--apns-sandbox` | `false` | 默认回退是否使用 Apple Sandbox APNs（客户端注册时亦会自动携带环境标志） |
| `CELLBRIDGE_NODE_ID` | `--node-id` | `primary` | 联邦集群节点唯一标识（如 `cn`、`global`） |
| `CELLBRIDGE_NODE_REGION` | `--node-region` | `auto` | 节点区域标签（`cn`、`global` 或 `auto`） |
| `CELLBRIDGE_PEER_URL` | `--peer-url` | 空 | 对端集群节点 mTLS 专线地址（如 `wss://cn.example.com:8443/ws/peer`） |
| `CELLBRIDGE_PEER_QUIC_LISTEN` | `--peer-quic-listen` | `0.0.0.0:3480` | 双节点 WSS 认证后才绑定的 QUIC DATAGRAM 语音端口，设为 `off` 可禁用 |
| `CELLBRIDGE_ALT_PUBLIC_HOST` | `--alt-public-host` | 空 | 对端集群节点静态公网 `host[:port]`（对等握手后亦会自动动态学习） |

---

## 8. 健康检查、备份与迁移

- **健康探测接口 (`GET /healthz`)**：
  ```bash
  curl -sk https://127.0.0.1:8443/healthz | jq .
  ```
  返回 JSON 包含服务状态、推送模式（`zero_knowledge_relay` / `direct_p8` / `disabled`）、媒体端口绑定状态、安卓与 iOS 在线状态、联邦集群对端连通性及活跃媒体桥接统计。
- **备份与迁移**：
  服务端全部持久化状态均收敛在单一 `CELLBRIDGE_DATA_DIR`（默认 `/data`）目录下（含 `certs/` 密钥与 `cellbridge.sqlite` WAL 数据库）。迁移服务器时只需打包拷贝 `/data` 目录并在新服务器更新 `CELLBRIDGE_PUBLIC_IP`（若使用 IP 直连而非域名，可在 iPhone「网关 → 管理 → 节点地址」更新新 IP），所有历史短信与加密密钥均可无缝保留。
