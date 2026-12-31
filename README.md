# CarWithin 雅迪 5 寸优化版（CarWithin Yadea）

[![Platform: iOS 16.0+](https://img.shields.io/badge/iOS-16.0%2B-blue)](#下载与安装) [![Release](https://img.shields.io/github/v/release/xiaoming-crypto/carwithin-yadea?label=release)](https://github.com/xiaoming-crypto/carwithin-yadea/releases/latest) [![Upstream](https://img.shields.io/badge/upstream-xmz28%2FCarWithin-lightgrey)](https://github.com/xmz28/CarWithin)

基于上游 [xmz28/CarWithin](https://github.com/xmz28/CarWithin)（当前基线 **1.4.1**）同步维护的 **雅迪 5 寸仪表优化分支**。完整保留上游同机 CarPlay、兼容/混合模式与 GPS 数字仪表、随车自动化、浏览器 / CarLife / AirPlay 输出、灵动岛实时活动、多品牌摩托与电动车仪表及 BMS 电池卡片等能力，并针对雅迪 5 寸实车骑行场景做了全面重构与稳定性优化。

---

## 一、雅迪 5 寸专项优化

- **独立 CPU 软件渲染管线（解决锁屏/后台退出）**
  - 视频渲染与 JPEG 编码独立调度，不再阻塞本机 H.264 解码队列；
  - 使用 CPU 软件 `CIContext` 渲染与无 GPU IOSurface 缓冲复用 + `autoreleasepool` 逐帧回收，iPhone 锁屏/放兜里长途骑行不断流、不被系统以 GPU/内存占用杀后台。
- **2.4GHz 抗干扰与防断连机制**
  - UDP 8889 分片微间隔 Pacing 发送 + `ENOBUFS (errno 55)` 瞬时无线拥塞不主动拆线；
  - 4 级拥塞自适应降档退避（动态压图尺寸、下调发帧间隔、帧率上限自适应），蓝牙听歌 + 投屏同频并发时稳定不崩；
  - 静态画面编码结果缓存与低频保活发送，大幅降低 iPhone 发热与 Wi-Fi 吞吐压力。
- **断线极速重连 + 离车待机回连**
  - `0.5s → 1s → 1.5s → 2s → 3s` 指数退避快速重连，`0x20` 握手卡死时自动发 `0x13` 清理并重发 `0x10`；
  - 中途离车断开热点时，自动转入后台静默等待，重新靠近车辆连上雅迪 Wi-Fi 后无需再操作手机即可自动回连。
- **丰富的雅迪专属调节项（设置 → 输出设置）**
  - **目标帧率**：自动 / 6 / 8 / 10 / 12 / 15 FPS
  - **画质与抗卡顿**：流畅 / 均衡 / 清晰 / 高画质
  - **画面缩放与上下位置**：实时调整居中裁切与垂直偏移
  - **断线自动重连开关**
- **雅迪无感连接（三层联动）**
  - 前台自动探测雅迪 `8888` 端口（同 `/24` 网段安全校验）自动开投；
  - 原生快捷指令动作 **「启动 CarWithin 投屏」** / **「停止 CarWithin 投屏」** + URL Scheme（`carwithin://start`、`carwithin://stop`）；
  - 后台保持下的离车待机与回车自动续投。
- **按车速自动调节媒体音量（设置 → 声音）**
  - 投屏期间实时监测 GPS 车速（支持锁屏后台），默认 **车速 ≤ 10 km/h 自动调至 20%**、**车速回升至 ≥ 12 km/h 自动调至 70%**，带 2 km/h 防抖回差避免等红灯反复跳变；支持自定义触发车速与高低速目标音量。
- **蓝牙音量键双模式独立隔离（解决 Issue #1）**
  - 将 **「原车调音量」** 与 **「CarPlay 按键」** 拆分为两个完全独立、互不干扰的模式：原车调音量模式下绝不拦截音量键、不拨回音量、不触发 CarPlay 按键；CarPlay 按键模式下专注映射按键并保持音量锚点稳定；
  - 提供 **主界面一键分段切换卡片**、**卡片左右滑切换**、**硬件音量键交替手势切换**（支持 `关闭` / `快按 音量＋/－ 交替` / `交替连按 3 下`）、**快捷指令**（`切换音量键模式` / `切到 CarPlay 按键模式` / `切到原车调音量模式`，支持操作按钮与轻点背面后台运行）及 **URL Scheme**（`carwithin://volume-mode/toggle`、`/carplay`、`/native`）；
  - 可选 **「调音量后自动切回」**（关闭 / 5 / 10 / 15 / 30 秒），每次手动调音量自动续期倒计时，并支持一键取消保持原车模式。
- **每日自动追平上游 + App 内 OTA**
  - GitHub Actions 每日检查 `xmz28/CarWithin` 主线更新，自动合入并触发 Mac 云端编译 `.ipa` 与 `ios-update.json` 发布到 Releases；
  - App 内「设置 → 关于 → 检查更新」直接检测本仓库最新版本，一键下载 IPA 供签名升级。

---

## 二、下载与安装

1. 前往本仓库 [Releases 页面](https://github.com/xiaoming-crypto/carwithin-yadea/releases/latest) 下载最新的 `CarWithin-Yadea-*-unsigned.ipa`。
2. 使用个人常用侧载签名工具（如爱思助手、TrollStore / 巨魔、AltStore、SideStore、Sideloadly 等）自行签名并安装。
   - **SideStore 安装弹窗说明**：如弹出 `App Contains Extensions`，建议选 **第 2 项 `Register App ID for Each Extension`**（占用 2 个 App ID，保留灵动岛实时活动），或选 **第 3 项 `Remove App Extensions`**（仅占 1 个 App ID，免费 Apple ID 额度紧张时推荐）。
3. **系统要求**：最低 iOS / iPadOS **16.0**（arm64）。
4. **MFi 身份说明**：
   - 公开构建的 IPA 为**纯净未签名包**，源码与公开 Release 不包含任何 MFi 私钥；
   - 首次使用时请自备并导入 MFi 身份（`certificate.p7b`、`leaf.cer`、`private.x963`）至 `Documents/IdentityImport` 目录，导入后会自动写入本机 Keychain，**后续同签名覆盖升级 OTA 时 Keychain 中的身份会持续保留，无需重复导入**。

---

## 三、雅迪 5 寸快速上手与无感连接设置

### 1. 基础准备

1. 在 iPhone「设置 → 无线局域网」连接雅迪仪表热点（以 `YD` 开头、`ICM` 结尾，默认网关 `192.168.7.1`），并在仪表上打开投屏页面。
2. 建议系统开启以下两项以支持锁屏骑行：
   - 系统 **「设置 → 通用 → CarPlay → CarWithin → 锁定时允许 CarPlay」**；
   - App 首页下方开启 **「锁屏与后台继续运行」**。
3. 在 App「设置 → 当前输出」选择 **「雅迪 5 寸」**，IP 留空会自动识别同网段 `.1` 网关（若无效可手动填 `192.168.7.1`）。

### 2. 配置「连上 Wi-Fi 自动开投」（支持锁屏后台无感启动）

1. 更新或首次安装后，**先解锁打开一次 CarWithin**（会自动将 Keychain 中的 MFi 身份和 Wi-Fi 配置升级为解锁后可后台读取）。
2. 打开 iPhone **「快捷指令 → 自动化 → +」**；
3. 选择 **「无线局域网」** → 点击「选取」勾选雅迪仪表热点（`YD…ICM`）→ 保持 **「加入时」**；
4. 选择 **「立即运行」**，关闭「运行时通知」；
5. 点击「下一步 → 新建空白自动化」，搜索并添加 **「启动 CarWithin 投屏」**（支持锁屏状态直接在后台拉起投屏；请勿使用「打开 URL」），完成即可。
6. （可选）如需离开车辆自动停止投屏，可再新建一条「离开雅迪热点 → 立即运行 → 停止 CarWithin 投屏」的自动化。若希望中途短暂下车回车后免解锁后台自动恢复，则不必添加离开停止自动化。

---

## 四、仓库维护与协议说明

- 雅迪逆向协议分析与调优记录：见 [`docs/YADEA-PROTOCOL.md`](docs/YADEA-PROTOCOL.md)
- 自动同步上游工作流：见 [`.github/workflows/sync-upstream.yml`](.github/workflows/sync-upstream.yml)（配置了 `README.md` 防覆盖保护）
- 自动构建与 OTA 发布工作流：见 [`.github/workflows/build-ipa.yml`](.github/workflows/build-ipa.yml)

### 致谢与上游

本项目基于 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) 构建并持续同步上游更新，感谢上游作者与所有贡献者在 CarPlay 接收端与各车型仪表协议上打下的坚实基础。
