# AirCall 系统架构与密码学安全设计

AirCall（底层协议名 `CellBridge`）采用现代开源自托管生态（如 Tailscale、Home Assistant、Vaultwarden、Bark）广泛验证的 **「私有自托管核心中继 + GitHub Releases 安卓特权网关 + 标准 iOS 客户端（配合零知识盲转发推送网关）」** 三端解耦架构。

用户的**控制信令、双向语音 RTP 媒体流、短信数据库与防骚扰策略 100% 运行在自己的服务器上**；同时无需购买 `$99/年` Apple 开发者账号、无需使用 Xcode 重签名编译、也无需连接电脑执行 ADB 命令即可完成双端设备配对与日常使用。

---

## 1. 端到端生产拓扑

```mermaid
flowchart LR
    subgraph Android["Rooted Android 13+ 蜂窝网关\n(APK + 通用 Magisk/KSU/APatch 模块)"]
        A1["三层纯数字通话音频引擎\nMODE_CALL_REDIRECT / TYPE_TELEPHONY / COMPAT"]
        A2["双卡 & eSIM 电话接管 + 验证码防拦截"]
        A3["CallScreeningService + 极性感知停充守护"]
    end

    subgraph UserCluster["用户自托管服务端（单节点或 CN ↔ Global 双活联邦）"]
        S1["零配置自动初始化 PKI 与 E2EE 密钥\n(--auto-init + /api/v1/enroll)"]
        S2["单端口 TLS 1.3 + ICE-TCP 协议分流\n(8443/tcp · SQLite WAL · 云端防骚扰)"]
        S3["Pion WebRTC 零转码 Opus 直通桥接\n(3479/udp ICEUDPMux + 3478/udp TURN)"]
    end

    subgraph OfficialRelay["无状态盲转发推送网关\n(cellbridge-server push-relay)"]
        R1["零知识密文代理\n(仅持有 App Store .p8 密钥 · 零数据库)"]
    end

    subgraph APNs["Apple Push Notification service"]
        P1["HTTP/2 PushKit VoIP & Time-Sensitive APNs"]
    end

    subgraph iPhone["iPhone 客户端\n(com.cellbridge.ios · iOS 17.4+)"]
        I1["VoIPPushManager (<0.1ms AES-GCM 内存解密)\nCallKit (外版) / LiveCommunicationKit (国行 CH/A)"]
        I2["NotificationServiceExt\n锁屏验证码提取 & 共享 SQLite WAL"]
        I3["WebRTC Opus 48kHz + 手动 RTCAudioSession"]
    end

    Android <-->|"TLS 1.3 双向 mTLS (每设备独立 P-256)\n+ SRTP (3479/udp 或 8443/tcp)"| UserCluster
    UserCluster <-->|"TLS 1.3 锚定 CA / 双 CA + Ed25519 JWT\n+ SRTP (3479/udp 或 8443/tcp)"| iPhone
    UserCluster -->|"仅发送 AES-256-GCM 密文\n(encrypted_voip / encrypted_sms)"| OfficialRelay
    OfficialRelay -->|"ES256 .p8 HTTP/2 盲签转发"| APNs
    APNs -->|"密文推送唤醒"| iPhone
```

---

## 2. 三端分发与信任边界

### 2.1 零摩擦自托管服务端 (`server/`)

1. **首次启动自动初始化 (`--auto-init`，默认开启)**：
   - 当挂载全新的 `/data` 目录启动时，`cellbridge-server` 自动在 `<data-dir>/certs/` 生成全套密码学基础设施：
     - 私有 **ECDSA P-256 Root CA**（`ca.crt` + `ca.key`）以及自动探测网卡与公网 SAN 的 **TLS 1.3 服务端叶子证书**（`server.crt` + `server.key`）。
     - 符合 Apple SC-081v3 有效期规范的 **45 天服务端叶子证书后台自动续期协程**（Root CA 保持不变，已配对手机零感知）。
     - 用于签发 iOS 客户端身份令牌的 **Ed25519** 密钥对（`ios-ed25519.key`）。
     - 仅在用户服务端与个人 iPhone 之间共享的 **256 位 `AES-256-GCM` 端到端推送加密密钥**（`sms-aes256`）。
   - 首次启动自动向日志输出 24 小时有效的**一次性配对码横幅**（`CB-XXXX-XXXX-XXXX-XXXX`、`cellbridge://enroll?...` 深度链接与终端原生 UTF-8 二维码）。
2. **动态 OTA 设备配对与独立凭证签发 (`POST /api/v1/enroll`)**：
   - 每个配对码在 SQLite `enrollment_tokens` 表中按角色（`android` / `ios`）严格限制**单次核销**，并受源 IP 防暴力破解限流保护。
   - **Android 核销**：服务端利用私有 Root CA 动态签发**每台安卓设备专属的 ECDSA P-256 mTLS 客户端证书**（`CN=android-<device_id>`）。即便未来某台备用机遗失或淘汰，也可通过 `devices revoke` 单独拉黑该证书指纹，绝不影响其他已配对设备。
   - **iOS 核销**：基于 URL 中携带的 `ca_fp`（Root CA SHA-256 指纹）完成首次 TLS 1.3 证书校验后，服务端签发**每台 iPhone 专属的 Ed25519 JWT**（`sub=<device_id>`），并安全下发 Root CA PEM 与 32 字节 `AES-256-GCM` 密钥至 iOS App Group Keychain。
   - **Let's Encrypt / 公网证书双 CA 兼容**：当服务端配置了公网 ACME / Let's Encrypt 证书作为外部 TLS 证书，同时保留内部 `--tls-client-ca` 用于安卓 mTLS 与集群互联时，iOS `NWConnection` TLS 1.3 栈原生支持系统信任链与锚定 Root CA 双轨验证。

### 2.2 通用 Android 13+ 特权网关 (`android/`)

1. **双形态构建产物 (`.github/workflows/release.yml`)**：
   - `CellBridgeAgent-<tag>.apk`：启用 R8 压缩优化的签名版 Release APK。
   - `CellBridge-Magisk-<tag>.zip`：通用 Magisk / KernelSU / APatch 特权模块，将 APK 挂载至 `/system/priv-app/CellBridgeAgent/CellBridgeAgent.apk`，注入 `CALL_AUDIO_INTERCEPTION`、`MODIFY_AUDIO_ROUTING`、`CAPTURE_AUDIO_OUTPUT`、`CONTROL_INCALL_EXPERIENCE` 特权白名单，按需动态追加厂商 SELinux 规则，并自动豁免 ColorOS / HyperOS / OneUI / OriginOS 后台冻结器。
2. **Direct-Boot 无人值守自启动**：
   - 配对签发的 mTLS 客户端证书与节点配置保存在 `DeviceProtectedStorageContext`（Direct-Boot 设备加密区）。安卓备用机在夜间系统更新或意外断电重启后，**无需人工点亮屏幕输入锁屏密码**，`LOCKED_BOOT_COMPLETED` 即可拉起 `BridgeForegroundService` 重连服务端接管双卡。

### 2.3 iOS 客户端与无状态零知识盲推送 (`ios/` + `push-relay`)

1. **为何需要零知识盲转发推送网关**：
   - Apple 规定唤醒官方上架 iOS 客户端（固定 Bundle ID）的所有 PushKit VoIP 与 APNs 请求，必须由发布者的 Apple 开发者 `.p8` 私钥签名。
   - 开源服务端不可能内置发布者的 `.p8` 私钥；而强迫每位用户每年花 `$99` 注册苹果开发者并用 Mac 编译 Xcode 则会极大抬高自托管门槛。
2. **端到端密码学零知识保证 (`server/internal/push/`)**：
   - 用户自托管的 `cellbridge-server` 在发往外部网络前，使用本地私有 `AES-256-GCM` 密钥将全部敏感载荷密封为二进制认证密文（`nonce[12] || ciphertext || tag[16]`）：
     - 来电唤醒 → `encrypted_voip`（彻底隐藏主叫号码、联系人、SIM 卡标签与预协商 SDP）。
     - 短信与验证码 → `encrypted_sms`（彻底隐藏发件人、短信正文与银行/登录验证码）。
     - 硬件与高温告警 → `encrypted_alert`。
   - 自托管服务端仅向 `cellbridge-server push-relay` 提交 `{push_type, device_token, dedup_id, encrypted_payload}`。
   - `push-relay` **100% 无状态（零数据库、零持久化存储）**，从不接触用户的 `AES-256-GCM` 密钥；仅负责源 IP / 设备令牌速率限制、基于 `dedup_id = SHA-256(call_id)` 的单通来电防重推校验，以及使用 `.p8` 证书通过 HTTP/2 盲签转发至 Apple APNs。
   - 拥有个人付费开发者账号的进阶用户，随时可在自托管服务端配置 `--apns-p8` 跳过中继直连 `api.push.apple.com`。
3. **PushKit 单次唤醒铁律与内存级同步解密**：
   - `VoIPPushManager` 在收到 `pushRegistry(_:didReceiveIncomingPushWith:for:completion:)` 回调的同一事件循环内，使用 `CryptoKit.AES.GCM.open` 在内存中同步解密 `encrypted_voip`（耗时 `< 0.1 ms`，零网络 I/O），并无条件立即向 `CallKit`（外版）或 `LiveCommunicationKit`（国行 `CH/A`，`iOS 17.4+`）上报来电，随后调用 `completion()`。
   - 若主叫方在 iPhone 接听前提前挂断，服务端**绝不发送第二次 VoIP Push**，而是通过 WebSocket 下发 `call.hangup(REMOTE_CANCEL)`（或在连接建立时的 `SyncSnapshot` 中同步取消状态），彻底杜绝 iOS 系统因未上报来电强杀进程或拉黑推送证书。

---

## 3. 控制面与零转码媒体面设计

### 3.1 统一控制面协议 (`proto/cellbridge/v1/bridge.proto`)

- 所有信令、双卡状态遥测、WebRTC SDP/ICE 交换、短信收发与防骚扰策略同步均复用单一 TLS 1.3 WebSocket 长连接（`/ws`）。
- 线级编码同时支持**紧凑二进制 Protobuf**（Android 端默认）与**规范化强类型 JSON Envelope**（iOS 端 `?format=json`），统一通过单调递增 `seq`、`ack` 与幂等 `msg_id (UUIDv4)` 保障弱网重连时的离线消息补齐与去重。

### 3.2 单端口 `:8443/tcp` 协议分流 (`server/internal/media/portmux.go`)

针对企业内网、校园网或海外酒店 Wi-Fi 封禁全部 UDP 端口的极端网络环境，`SplitSinglePortTCP` 在单一 `:8443/tcp` 监听套接字上实现了零拷贝首包分类：

- 接受 TCP 连接后非破坏性嗅探前 4 个字节（`rewoundConn` 回放缓冲）：
  - **RFC 4571 WebRTC ICE-TCP 首包**：前 2 字节为大端序长度（`20..512`），紧跟 STUN Binding Request 魔数 `0x00 0x01` → 直接分流至 `pion/webrtc` 的 `ICETCPMux`。
  - **TLS 1.2/1.3 握手或 HTTP 请求**：TLS ClientHello 以 `0x16 0x03` 开头（对应大端数值 `5635`），HTTP 方法首字母对应数值 `>= 16384` → 无损分流至标准 `crypto/tls` HTTPS / WSS 服务。
- 由此无需额外开放任何辅助 TCP 媒体端口，单靠 `8443/tcp` 即可同时完成信令握手与 WebRTC 语音兜底传输。

### 3.3 零转码 Opus RTP 媒体桥接 (`server/internal/media/bridge.go`)

- 在正常 UDP 可达网络下，服务端使用 `pion/webrtc/v4` 的 `ICEUDPMux` 将所有并发通话收敛在单一 **`3479/udp`** 端口，并配套内置 **`3478/udp` `pion/turn/v4`**（动态签发短期 HMAC-SHA1 TURN REST 凭证）。
- 服务端分别与 Android 网关和 iPhone 建立独立的 `PeerConnection`，统一锁定 `audio/opus`（`48000Hz/2`, `minptime=10;useinbandfec=1;usedtx=1`, `20 ms` 帧长）。
- 通过 `TrackRemote` → `TrackLocalStaticRTP` 直接在内核套接字缓冲区间零拷贝转发加密前的 RTP 负载，**服务端零 PCM 解码、零重采样转码**，单核即可承载极低延迟的全双工语音转发，CPU 占用接近于零。

---

## 4. 境内外双节点 Active-Active 联邦集群 (`server/internal/signaling/federation.go`)

当安卓网关放置在境内家庭宽带/云主机（低延迟接入运营商基带），而用户携带 iPhone 在海外出差或漫游时，单节点往往面临跨境链路抖动或境内主机访问 Apple APNs 受阻的问题。AirCall 内置了轻量级双节点对等联邦机制：

```mermaid
flowchart LR
    Android["境内安卓网关"] <-->|"就近接入"| CN["国内节点 (node-id: cn)\n:8443/tcp · :3479/udp"]
    CN <==>|"/ws/peer · WSS 双向认证\n控制消息与语音回退"| Global["国际节点 (node-id: global)\n:8443/tcp · :3479/udp"]
    CN <-->|"首选 QUIC DATAGRAM · UDP 3480\nOpus RTP"| Global
    Global <-->|"就近接入"| iPhone["海外漫游 iPhone"]
    Global -->|"跨境推送自动委派"| APNs["push-relay / Apple APNs"]
```

1. **共享信任根与专用 Peer mTLS 专线**：
   - 通过 `cellbridge-server cluster export` 与 `cluster join`，国内节点与国际节点共享同一套私有 Root CA、Ed25519 验签公钥与 `AES-256-GCM` 端到端密钥，同时为集群互联单独签发 `Org = CellBridge Cluster Peer` 专用 mTLS 证书。
   - 两节点通过 `wss://<peer>:8443/ws/peer` 建立启用了 `TCP_NODELAY` 的持久双向 mTLS 隧道（断线 1s–15s 指数退避重连）。
2. **无外部数据库的状态最终一致同步**：
   - 隧道握手后自动交换增量/全量 `ClusterSyncSnapshot`，实时同步已配对设备表、已吊销凭证黑名单、离线未读短信、通话记录与双卡防骚扰策略。任一节点执行 `enroll` 或 `devices revoke` 会立即广播至对端节点生效。
3. **跨节点实时语音桥接与推送委派**：
   - 当 Android 和 iPhone 连接不同节点时，两端各自与所连节点完成 WebRTC SDP/ICE 协商。节点间语音默认优先使用 [QUIC DATAGRAM](deployment.md#quic-节点间语音)，在路径就绪前通过 `/ws/peer` 的二进制帧转发 Opus RTP，控制消息和状态同步始终走 WSS。
   - 节点建立双向认证的 WSS 连接后才绑定独立 UDP 端口（默认 `3480`），通过 WSS 交换会话专用的临时 TLS 证书和 UDP 监听端口。发起 WSS 连接的节点担任 QUIC 客户端，连接到 WSS 直连对端的 IPv4 地址及对端声明的 UDP 端口。双方只信任本次会话中对端提供的证书。
   - 预热和跨节点通话期间每 100 毫秒发送探测包。连续收到 3 个 RTT 不超过 150 毫秒的应答后，节点才会选用 QUIC。就绪后，空闲期降至每秒一个小包。
   - 通话期 300 毫秒未收到及时应答，或约 1 秒内 QUIC 新增估计丢包至少 3 个且达到发包量的 10% 时，发送端会退回 WSS。回退后至少等待 2 秒，再根据连续成功应答恢复。两端独立判断，切换期间两个方向可能使用不同通道。
   - 协商成功后，两条通道共用每通电话、每个方向的 64 位序号。接收端去重，允许最近 5 个缺口在发现后 120 毫秒内补齐。接收端不主动等待，后续包可先交给 WebRTC。详见[跨节点音频周期评估](peer-audio-report.md)。
   - QUIC 路径健康后，每个数据报承载一个 RTP 包，过大的包仍通过 WSS 转发。QUIC 数据报丢失时不会重传，后续语音包可继续交付。对端版本不支持、仅一端启用或 QUIC 路径不可用时，语音沿用或回退到 WSS。手机与节点间的 WebRTC、TURN 和同节点通话路径保持不变。
   - 若 `cn` 节点未配置推送通道或直连 APNs 受阻，来电与新短信会自动通过联邦专线委派给具备推送能力的 `global` 节点触发唤醒（内置 `PushDelegated` 标记严防循环转发与重复推送）。

在 iPhone 上，**自动优选** 按实测延迟选路。指定 **国内节点** 或 **国际节点** 后，启动和重连跳过测速。节点地区优先采用 `/healthz` 返回的 `node_region` 或 `node_id`，固定连接时可使用已缓存的地区。无法识别地区的自建节点显示地址。

---

## 5. 系统级跨平台防骚扰与云端情报中心 (`shield/`)

AirCall 将骚扰电话拦截前置到 **iPhone 响铃之前**，由安卓端 `shield/` 模块与服务端 `shield.go` / `intel.go` 协同完成：

1. **双层静默拦截点**：
   - **第一层（安卓系统 `CallScreeningService`）**：当授予 `ROLE_CALL_SCREENING` 时，`BridgeCallScreeningService` 在系统响铃前执行本地规则与 `< 250 ms` 实时服务端云库查询，命中后直接调用系统 `disallowCall + rejectCall` 静默挂断。
   - **第二层（服务端 Pre-PushKit 守门员）**：即便安卓端运行在未授予筛选角色的伴生模式下，服务端收到 `call.inbound_ringing` 时也会先执行 `EvaluateInboundCall`；一旦判定拦截，立即向安卓下发挂断指令并记录 `HANGUP_REASON_SPAM_INTERCEPTED` 拦截日志，**绝不向 iPhone 发送 VoIP 唤醒推送**。
2. **双卡独立精细策略 (`SimShieldRule`)**：
   - 支持按 SIM 1 / SIM 2 独立开关：漫游/保号卡全部拒接、隐藏/匿名主叫拦截、非通讯录陌生人拦截、营销专线拦截（拦截 `400*`/`800*`/`1010*` 与 7 位以上 `95*`，精准保留 `955xx` 五位银行与运营商官方热线）、虚拟运营商号段（`170/171/162/165/167`）、非 `+86` 国际来电拦截、**3 分钟内二次重拨防误拦突破**以及自定义夜间静音时段。
3. **隐私保护通讯录哈希与联邦情报汇聚**：
   - iPhone 通讯录白名单仅上传 `SHA-256("cb-contact:" + 规范化号码)` 的前 16 位十六进制截断哈希（`contact_hashes`），服务端无法逆向还原用户通讯录。
   - 支持自动提取安卓原生防骚扰数据库的云端标记（`OemHarassmentSyncBridge` → `OEM_CLOUD_MARK`）、周期拉取远程 TXT/JSON 骚扰号段订阅源，以及对接自定义外部 HTTP Webhook。

---

## 6. 端口与协议矩阵

| 端口 / 协议 | 方向 | 所属组件 | 功能职责 |
| :--- | :--- | :--- | :--- |
| `8443/tcp` (TLS 1.3 + ICE-TCP) | 入站（客户端 / 对端集群节点 → 服务端） | `cellbridge-server` | `/ws` 双端控制面信令、`/ws/peer` 双节点联邦 mTLS 专线、`/api/v1/enroll` OTA 配对、`/healthz` 健康检查、以及 RFC 4571 WebRTC ICE-TCP 语音兜底 |
| `3479/udp` (ICE / DTLS / SRTP) | 入站（客户端 → 服务端） | `pion/webrtc/v4` `ICEUDPMux` | 所有并发通话共享的单端口 `48 kHz` Opus RTP 零转码直通转发 |
| `3478/udp` + `49152-49252/udp` | 入站（客户端 → 服务端） | `pion/turn/v4` | 内置 TURN 穿透服务（动态短期 HMAC-SHA1 凭证，应对 5G 对称 NAT 与严格防火墙） |
| `3480/udp` | 节点间双向，仅允许对端 IPv4 | QUIC DATAGRAM | 跨节点语音默认首选，单节点不监听，可设置 `--peer-quic-listen off` 关闭 |
| `443/tcp` (HTTPS / HTTP/2) | 出站（服务端 → 推送网关 / Apple） | `push-relay` / Apple APNs | 发送 `AES-256-GCM` 端到端密封的 VoIP 来电唤醒与短信通知（`POST /v1/push` 或直连 `api.push.apple.com`） |
| `443/tcp` (HTTPS) | 出站（iPhone → `ezip.net.cn`） | 「网关」页 | 已配对且未通话时独立请求 `https://ezip.net.cn/api/ip`，仅提示出口 IP、地区及节点建议。请求不携带配对信息，App 不持久化出口 IP。 |

关于呼出回铃物理隔离、三层数字通话音频热切策略及真机故障排查细节，请进一步参阅 [通话音频链路、回铃隔离与故障排查指南](outbound-audio.md)。
