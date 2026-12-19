# BiliDown · iOS 端 B 站视频下载器（源码 + 自动打包）

一个 SwiftUI 写的 iOS App：粘贴链接 → 选择 1080P → 多线程分段下载 → 合成 MP4 → 存相册。
仓库自带 GitHub Actions 工作流，推上去就会自动编译出**未签名 IPA**，你下载后用自己的证书签名安装。

## 一、功能

- 支持输入：完整视频链接、`BV` 号、`av` 号、`b23.tv` 短链、带 `?p=N` 的多分 P
- 画质：1080P（qn=80）/ 720P / 480P / 360P
- 多线程分段下载：`Range` 请求切片并发拉取，线程数 1–16 可调（默认 8）
- 自动把 DASH 的「纯视频 m4s」+「纯音频 m4s」用 AVFoundation 合成 mp4（优先直通不重编码）
- 完成后自动存相册，也可以分享/导出
- 登录态内置官方网页登录，Cookie 只存本机 UserDefaults

## 二、目录结构

```
BiliDown/
├── project.yml                     # XcodeGen 工程描述
├── .github/workflows/build.yml     # 云端编译出未签名 IPA
└── BiliDown/
    ├── Info.plist
    ├── BiliDownApp.swift           # 入口
    ├── ContentView.swift           # 主界面
    ├── LoginView.swift             # WKWebView 登录 + Cookie 抓取
    ├── CookieStore.swift           # Cookie 持久化 / buvid3 补充
    ├── WBI.swift                   # wbi 签名（w_rid 计算）
    ├── BiliAPI.swift               # 链接解析 / pagelist / playurl
    ├── MultiPartDownloader.swift   # 多线程分段下载 + 单连接回退
    ├── Muxer.swift                 # 音视频合成
    └── DownloadManager.swift       # 任务调度 + 进度 / 速度 + 存相册
```

## 三、打 IPA（不用 Mac）

1. 在 GitHub 新建仓库，把本文件夹（包含 `.github` 目录）整体上传
2. 进仓库 → `Actions` → 左侧 `build-unsigned-ipa` → `Run workflow`
3. 约 3–6 分钟后，打开那次运行的页面，**页面底部 Artifacts** 里下载 `BiliDown-unsigned-ipa.zip`
4. 解压得到 `BiliDown-unsigned.ipa`，用你自己的证书签（Sideloadly / AltStore / 企业签名工具都行）

> 注意：`.github/workflows/` 是以点开头的隐藏目录，网页上传时如果只拖文件容易漏掉，建议用 `git push` 或者 GitHub Desktop。

## 四、有 Mac 的情况

```bash
brew install xcodegen
cd BiliDown
xcodegen generate
open BiliDown.xcodeproj      # 选自己的 Team，直接 Run 或 Archive
```

## 五、关键实现说明

- **为什么必须登录**：`playurl` 不带 `SESSDATA` 时最高只给 360P/480P。App 里用官方登录页登录一次即可。
- **为什么单连接慢**：`URLSession` 默认 `httpMaximumConnectionsPerHost = 6`，代码里已改成跟线程数一致，否则开 32 线程也只有 6 条并发。
- **Range 探测**：先发 `Range: bytes=0-0`，返回 206 且带 `Content-Range` 才走分段，否则自动回退单连接，避免把整片重复下 N 份。
- **慢片踢掉重连（v2 核心）**：每个分片边下边落盘，看门狗每 2 秒采样一次各分片速度；低于 40KB/s 就取消这条连接，并从**该片已下载的字节位置**重开一条新连接，最多重试 6 次。一条卡住的慢连接不再拖累整体速度。
- **分片自适应**：单连接数不超过 32，同时按「总大小 / 3MB」限制最大分片数，避免小文件被切成很碎的请求。
- **备用地址**：`playurl` 会返回 `backupUrl`，主地址失败会自动换源。
- **CDN 必需的请求头**：`Referer: https://www.bilibili.com` 和移动端 UA，缺了会 403。

### v2 与 v1 的差异

| 项目 | v1 | v2 |
|---|---|---|
| 默认线程 / 上限 | 8 / 16 | 16 / 32 |
| 分片落盘 | 下完才落盘 | 边下边写，可断点续 |
| 慢分片处理 | 无（慢片拖全局） | 看门狗 2s 采样，<40KB/s 踢掉重连 |
| Range 被忽略 | 靠大小校验兜底 | 响应码直接判定 200 → 回退单连接 |
| 重试 | 整段重来 | 按分片断点续传，单片最多 6 次 |

> 实测这套做法能贴近 PC 端下载器（如 PCL 的自定义下载）的表现，但手机上受 WiFi 队列与抖包影响，32 线程通常不如 16–24 线程稳。
> 未做「多 IP 分散连接」：B 站 CDN 是 HTTPS，按 IP 直连会破坏证书校验（SNI 不匹配），iOS 上没法像 PC 端下载器那样安全地绕开。

### v3：H.264 强制选项

- 选流时优先挑 `codecid = 7`（H.264）；只有该清晰度没有 AVC 流时才退回 H.265
- 「兼容优先（H.264）」模式下，若源视频是 HEVC，**跳过直通、强制重编码为 H.264**（走 `AVAssetExportPresetHighestQuality`，`.mp4` 容器默认输出 H.264）
- 源已经是 AVC 时仍然直通，不重编码、不损失画质
- 下载完成后状态栏会显示实际封装编码，例如「完成（H.264 / AVC）」，可以自检
- 「原画质（不重编码）」模式则保留原流，画质无损但可能是 HEVC

> 重编码代价：1080P 大约接近实时（1 分钟视频约 30–60 秒），并会略微增加体积。若你的电脑硬解 H.265 正常，选「原画质」更划算。

## 六、已知限制

- 1080P+ / 1080P60 / 4K / HDR / 杜比需要大会员账号；付费课程、充电专属视频无法获取，本工程不含任何绕过逻辑。
- 首次安装后需要「设置 → 通用 → VPN与设备管理」信任证书（自签名场景）。
- 相册写入需要授权；未授权时文件仍保存在 App 沙盒内，可用「文件」App 取出。
- 仅用于个人离线观看，请勿二次分发或用于商业用途，风险自担。
