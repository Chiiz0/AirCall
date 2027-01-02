# AirCall

[English](README.md) · **简体中文**　[![CI](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml/badge.svg)](https://github.com/Chiiz0/AirCall/actions/workflows/ci.yml) [![MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**把 SIM 卡留在安卓手机里，出门只带 iPhone。** 在 iPhone 上接电话、选卡回拨、收发短信和复制验证码。支持双卡和 eSIM，安卓手机和 iPhone 可以连接不同的网络。

安卓手机负责连接运营商，你自己的服务器负责转发，iPhone 负责日常操作。安卓手机需要保持开机、有信号且能上网。通话和短信费用按所选 SIM 卡的套餐计算。

[快速开始](#快速开始) · [部署手册](docs/deployment.md) · [通话排障](docs/outbound-audio.md) · [安全说明](SECURITY.md)

## 在 iPhone 上使用

<table>
  <thead>
    <tr>
      <th width="25%" align="center">双卡拨号</th>
      <th width="25%" align="center">通话控制</th>
      <th width="25%" align="center">复制验证码</th>
      <th width="25%" align="center">骚扰拦截</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/screenshots/air-dial.png" alt="双卡信号和拨号键盘" /></td>
      <td><img src="docs/screenshots/air-call.jpg" alt="通话中的静音、免提、保留和数字键盘" /></td>
      <td><img src="docs/screenshots/air-inbox.png" alt="标有收信卡的会话列表和验证码复制按钮" /></td>
      <td><img src="docs/screenshots/air-shield.png" alt="两张卡的拦截规则和来电拦截记录" /></td>
    </tr>
  </tbody>
</table>

- **接打电话**　拨号前查看每张卡的信号。通话中可以保留、切换免提、输入分机号，或收起通话查看短信。支持 CallKit 和国行 iPhone 的 LiveCommunicationKit。
- **收发短信**　按联系人、号码或内容搜索。回复时可以切换发送卡，草稿随会话保留。收到验证码后可以直接复制。
- **分卡拦截**　例如，工作卡接听陌生来电，私人卡按时段拦截。可以放行指定号码、屏蔽整个号段，事后查看拦截原因。
- **网关状态**　远程查看安卓手机的电量、温度和双卡信号。支持的机型还能自动暂停和恢复充电。

## 展开 iPhone Duo

<table>
  <thead>
    <tr>
      <th width="50%" align="center">左边查最近通话，右边拨号</th>
      <th width="50%" align="center">对照会话列表阅读和回复</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/screenshots/duo-dial.png" alt="内屏同时显示通话记录和双卡拨号键盘" /></td>
      <td><img src="docs/screenshots/duo-sms.png" alt="内屏的短信列表、会话与发信卡选择" /></td>
    </tr>
  </tbody>
</table>

合上后继续当前会话，保留草稿和发信卡。半折时，通话信息和按键随折叠方向分区。支持 ProMotion 的设备由系统按滚动和转场需要调节刷新率。

<details>
<summary>查看 Duo 的通话和网关界面</summary>

<table>
  <thead>
    <tr>
      <th width="50%" align="center">通话信息和控制区</th>
      <th width="50%" align="center">两张卡的信号、网关电量和温度</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/screenshots/duo-call.jpg" alt="Duo 内屏的通话控制" /></td>
      <td><img src="docs/screenshots/duo-gateway.png" alt="Duo 网关概览和设备详情" /></td>
    </tr>
  </tbody>
</table>

</details>

截图来自 iOS 27.2 的 iPhone Air 和 iPhone Duo 模拟器，使用虚构联系人、示例短信和模拟通话。

## 快速开始

**只想先看看界面？** 安装 iOS 客户端后，进入「网关 → 节点地址与证书密钥 → 演示与调试」，打开「离线功能演示模式」后直接返回。无需配对即可浏览示例数据。演示时请勿拨号。

| 你需要 | 用途 |
| --- | --- |
| 已 Root 的 Android 13+ 手机 | 装有可用的 SIM 卡或 eSIM。建议使用备用机，系统模块可能接管默认拨号和来电筛查。 |
| 一台两端都能访问的服务器 | 下面用 Docker Compose 部署单个中继。跨地区使用可选配双节点。 |
| iOS 17.4+ 的 iPhone | 从源码安装需使用 Mac、Xcode 和自己的签名配置。完整的 [iPhone Duo 适配](https://developer.apple.com/iphone-duo/prepare/) 需使用 iOS 27.1 或更新的 SDK 构建。 |

### 1. 启动中继

服务器开放 TCP `8443` 用于配对和信令。为语音开放 UDP `3479`，为 TURN 中继开放 UDP `3478` 和 `49152–49252`。将下面的示例地址换成服务器的公网 IPv4。

```bash
git clone https://github.com/Chiiz0/AirCall.git
cd AirCall
export CELLBRIDGE_PUBLIC_IP=203.0.113.10
docker compose up -d --build
docker compose logs --no-log-prefix cellbridge-server
```

首次启动会生成配对二维码、链接和配对码。有效期为 24 小时，安卓和 iPhone 各可使用一次。请私下传递带证书指纹的链接或二维码，避免公开日志。建议将 `CELLBRIDGE_PUBLIC_IP` 写入本地仓库根目录的 `.env`，换终端后再部署也能沿用。

双节点之间的语音默认优先使用 [QUIC DATAGRAM](docs/deployment.md#quic-节点间语音)。两端通过 WSS 认证后才监听 UDP `3480`，单节点无需开放。仅向对端 IPv4 地址放行该端口，使用 Compose 时还需手动添加端口映射。信令和语音回退继续使用 WSS。如需仅使用 WSS，设置 `CELLBRIDGE_PEER_QUIC_LISTEN=off`。

### 2. 配对安卓网关

从 [Releases](https://github.com/Chiiz0/AirCall/releases) 获取对应版本的 `CellBridge-Magisk-*.zip`，或在仓库根目录运行 `make release-android` 生成 `android/build/cellbridge-android-magisk.zip`。用 Magisk、KernelSU 或 APatch 安装模块并重启。打开 AirCall，粘贴配对链接或输入服务器地址和配对码。

不同机型和系统版本对通话音频采集、麦克风注入和充电控制的支持不同。长期使用前，请按[音频验证指南](docs/outbound-audio.md)确认双方都能听见。

### 3. 连接 iPhone

1. 在 Xcode 打开 [CellBridge.xcodeproj](ios/CellBridge.xcodeproj)。给 `CellBridgeApp` 和 `NotificationServiceExt` 配置自己的团队与配套 Bundle ID，共用 App Group 和钥匙串访问组。同步修改 [SharedKeychain.swift](ios/CellBridgeApp/Shared/SharedKeychain.swift) 的 `appGroupIdentifier`。
2. 保留主应用的推送和时间敏感通知能力，选择 iPhone 运行 `CellBridgeApp`。打开「网关 → 扫码配对」，扫描中继输出的二维码。
3. 看到网关在线和正确的卡槽后，先用一条测试短信确认收发。**锁屏来电和短信通知还需配置推送**，可用与应用签名匹配的 APNs 凭据或兼容的推送中继。详见[部署手册第 6 节](docs/deployment.md#6-苹果推送服务配置二选一)。

<details>
<summary>补发配对码、管理设备和本地构建</summary>

在仓库根目录运行以下命令，生成有效期为 30 分钟的新配对码并查看设备列表。

```bash
docker compose exec cellbridge-server /usr/local/bin/cellbridge-server enroll
docker compose exec cellbridge-server /usr/local/bin/cellbridge-server devices list
```

设备丢失时，先核对设备 ID，再按[部署手册](docs/deployment.md)单独吊销。保留 `cellbridge_data` 持久卷，避免丢失配对状态和历史记录。

开发环境按需安装 Go 1.26+、JDK 17、Android SDK 34 和 Xcode。使用 `make server`、`make release-android` 或 `make ios` 分别构建。后者是免签名模拟器构建。`make test` 运行三端测试。

</details>

## 数据与隐私

- 自建中继的 SQLite 数据库保存短信正文、号码和通话记录。请保护服务器、密钥、日志及备份。来电和短信的推送内容在中继上加密，由 iPhone 解密。
- 联系人姓名在手机上解析。陌生号码筛查会同步号码摘要。若配置外部查号 Webhook，查号服务会收到来电号码。
- 已配对且未通话时，打开网关页会向 `ezip.net.cn` 查询出口 IP 和地区，用于建议中继节点。请求不带配对凭据。

[系统架构](docs/architecture.md) · [部署和双节点](docs/deployment.md) · [故障排查](docs/outbound-audio.md) · [安全反馈](SECURITY.md) · [参与贡献](CONTRIBUTING.md) · [更新记录](CHANGELOG.md) · [MIT 许可](LICENSE)
