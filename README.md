# LunaMotion — iPhone 体感控制影石 Luna Ultra 云台（最小原型）

用 iPhone 的姿态（CoreMotion）直接控制 Insta360 Luna Ultra 的云台俯仰和水平转动。举着手机转向哪边，云台就转过去。外加一个录制开关（开始 / 停止，带相机回报的状态和秒表）。

这是一个**协议字节已核对、已在 GitHub 的 macOS runner 上编译通过、带图传监视器和录制开关**的原型，不是成品 App：BLE 配对授权、相册浏览没有做。

现成产物：`LunaMotion-unsigned.ipa`（137 KB，arm64，iOS 16+，未签名，无描述文件），用 Sideloadly / AltStore 用自己的 Apple ID 重签即可装机。

## 为什么是这套结构

GitHub 上没有现成的"iPhone 陀螺仪 → Luna Ultra"仓库。现有项目分三类，本原型各取一部分：

| 来源 | 拿走了什么 |
|---|---|
| `xushenghong-web/LunaUltraContrl` | UCD2 协议细节、cmd 226 三个动作、可达范围实测值、体感该走"摇杆"而不是"绝对角度"的结论 |
| `JamesWu2023/LunaPods-Studio` | 姿态 → 云台的控制律形状（角速度 + 加速度前馈 + 位置误差）、失效即停的安全策略 |
| `erik-sutton95/OpenInstaCine` | 真实抓包帧夹具，用来把校验和与分帧钉死 |
| `apatassini/Insta360luna` | 录制命令（cmd 4 / 5 的正文形态）、cmd 15 状态字段（state / 秒数 / 张数）与 8208 推送 |
| `song-pt/Luna-Ultra-Monitor` | 图传（监视器）那一段：cmd 118 → cmd 1 的开流顺序、编码参数两套、媒体帧 9 字节内层头与子流 `0x20`、Annex-B 分包策略 |
| `jerryt92/LunaScope` | 图传在同一个 TCP 会话里跑、关预览要发 cmd 2 空正文这一结论 |

## 目录

```
LunaMotion/
├── App/                          SwiftUI App（监视器、连接、开关、灵敏度、遥测、日志）
│   ├── AppModel.swift            30 Hz 出指令 / 10 Hz 读角度 / 自动开图传
│   ├── ContentView.swift
│   ├── LiveMonitor.swift         Annex-B → CMSampleBuffer（压缩样本直喂解码层）
│   ├── LunaLog.swift             落盘日志：Documents/LunaMotion/luna-log.txt，可导出分享
│   ├── LiveMonitor.swift         VTDecompressionSession 解码管线 + 统计
│   ├── LivePreviewView.swift     CVPixelBuffer 渲染层（CALayer.contents，零拷贝）
│   ├── LunaMotionApp.swift
│   ├── MotionSource.swift        CoreMotion 封装
│   └── Info.plist                本地网络 + 运动权限说明
├── Core/                         纯 Swift 包（可在 Mac 上跑测试，不含 UIKit）
│   ├── Package.swift
│   ├── Sources/LunaMotionCore/
│   │   ├── UCD2.swift            分帧 + 校验和 + 粘包重组
│   │   ├── ProtobufWire.swift    只够用的 protobuf 读写
│   │   ├── LunaCommands.swift    cmd 226 正文、回复解析、可达范围、图传启停正文
│   │   ├── AnnexB.swift          图传码流：H.264/H.265 判定 + 帧组装 + AVCC
│   │   ├── LunaLink.swift        TCP 会话状态机（preface → greeting → 握手 → ready）
│   │   ├── HeadPose.swift        四元数 → yaw/pitch、校准、滑窗角速度
│   │   └── GimbalController.swift 两种控制模式 + 限位保护
│   └── Tests/LunaMotionCoreTests/ 用真实抓包帧做的断言
├── tools/verify_protocol.py      独立字节层自检（不依赖 Swift）
├── project.yml                   XcodeGen 工程描述
├── scripts/build_ipa.sh          Mac 上一键出 IPA
└── .github/workflows/build-ipa.yml  无 Mac 时的 CI 打包（未签名包）
```

## 跑起来

**先做这一步**：iPhone 在系统设置里加入相机热点（`192.168.42.x` 网段），并用官方 App 连过一次（授权凭证由 BLE 配对产生，本原型不实现 BLE）。

进 App 后的顺序：连上 → 监视器会自动开（画面在第一屏）→ 「录制」区确认「相机状态」是"待机" → 要录像就先在相机上切到录像模式 → 点「开始录制」（按钮会变成红色「停止录制」，右侧跟秒表走）→ 再开体感推云台。录完点「停止录制」。

开不出画面时不用猜：监视器区的「状态 / 媒体包 / 子流 / 编码」四行已经说明卡在哪一步，点「复制诊断」或到「日志」区点「导出日志文件」，把 `luna-log.txt` 发出来即可（同目录的 `media-sample.bin` 是码流前 1 MB）。

方式一，已有 Xcode：新建 iOS App 工程（SwiftUI，iOS 16+），把 `App/` 里的 4 个 swift 文件加进去，`Core` 用 *File → Add Package Dependencies → Add Local* 添加，然后对照 `project.yml` 改 `Info.plist` 相关键。

方式二，用 XcodeGen（推荐）：

```bash
brew install xcodegen
cd LunaMotion
xcodegen generate
open LunaMotion.xcodeproj
```

方式三，只跑逻辑测试（不需要真机、不需要相机）：

```bash
cd LunaMotion/Core
swift test
```

41 个测试，当前全通过（含录制命令体、录制状态两种解析形态、计时格式、云台回复字段编号、H.264/H.265 码流组装）。CI 里这一步设了 `continue-on-error`，看"绿勾"不算数，要翻日志末尾的 `Executed 41 tests, with 0 failures`。

不装 Swift 也能验证字节层：

```bash
python3 LunaMotion/tools/verify_protocol.py
```

## 怎么拿到 IPA

Windows 上直接出 IPA 是不可能的：`.ipa` 必须经 Xcode 编译 + 苹果签名链签名，没有别的合法路径。两条可行路线：

**路线 A：你有 Mac**

```bash
cd LunaMotion
DEVELOPMENT_TEAM=你的TeamID ./scripts/build_ipa.sh              # 开发签名
DEVELOPMENT_TEAM=你的TeamID METHOD=ad-hoc ./scripts/build_ipa.sh  # Ad Hoc
```

产物 `build/LunaMotion.ipa`。Team ID 在 developer.apple.com → Membership 看，10 位。只装自己手机用免费 Apple ID 也行，签名 7 天过期，到期重签一次。

**路线 B：你没有 Mac**

把仓库推到 GitHub，Actions 页面手动跑 `build-ipa`（工作流已放在 `.github/workflows/build-ipa.yml`）。它在 `macos-latest` runner 上编译出**未签名** `LunaMotion-unsigned.ipa`，下载后用 Sideloadly 或 AltStore 用自己的 Apple ID 重签装进手机。免费账号同样是 7 天。这条路线已实际跑通（run 51249719947，全部 9 个步骤通过，产物 138,600 字节）。

注意：`macos-14` 这类固定版本标签已被 GitHub 下线，用了会 1 秒内被取消；`.github/workflows/` 里只保留 `build-ipa.yml`（手动触发），排 macOS runner 偶尔要等十几分钟，被取消就重跑一次。

注意：未签名包不能直接双击安装，必须过第三方重签工具；这是苹果的签名机制决定的，不是包本身有问题。

## 协议要点

一条 UCD2 帧：

```
"UCD2" | ver=1 | hdrLen=12 | type | seq | payloadLen:u32le | payload | checksum:u32le
```

`type=4` 是命令，`payload` 前 9 字节是内层头：

```
code:u16le | contentType(=2 protobuf) | identifier:u32le(0x80000000 | requestID) | reserved:u16
```

校验和不是标准 CRC-32：初值 `0xFFFFFFFF`，每字节先 XOR 进低字节，再做 4 轮 MSB-first 表驱动（多项式 `0x04C11DB7`），无最终异或。`Core/Sources/LunaMotionCore/UCD2.swift` 与 `tools/verify_protocol.py` 是同一套逻辑的两份实现，都对齐过真实抓包帧。

云台命令都是 `cmd 226`，正文第一个字段是 action：

| 动作 | 字节形态 | 说明 |
|---|---|---|
| MOVE (1) | `08 01 12 <len> [08 zz(vertical)] [10 zz(horizontal)] 20 04` | 摇杆速度，sint32 zigzag，范围 ±60；尾部 `20 04` 缺少时部分固件不动 |
| SET_ANGLE (5) | `08 05 2a <len> [0d roll][15 pitch][1d yaw]` | 绝对角度（float32，度，零值省略）；yaw 超出 ±180 会被固件拒绝 |
| GET_ANGLE (6) | `08 06` | 回复 `grf=1 / roll=2 / pitch=3 / yaw=4` |

其他握手命令：`cmd 8` 设备信息、`cmd 15` 拍摄状态、`cmd 118 {1:5}` 唤醒云台、`cmd 39` 查授权、`cmd 86 {1:1}` 请求授权。

### 录制（cmd 4 / 5 / 15）

| 命令 | 字节形态 | 说明 |
|---|---|---|
| START_CAPTURE (4) | `08 01` | 模式在 **field 1**；`1` 普通录像、`9` 慢动作、`11` 纯视频（后两个要相机处在对应模式才被接受） |
| STOP_CAPTURE (5) | `10 01` | 模式在 **field 2**，写反相机会直接拒绝 |
| GET_CURRENT_CAPTURE_STATUS (15) | 空正文 | 回复是 `GetCurrentCaptureStatusResp{ status=1 }`，状态**套一层** field 1 |

`CameraCaptureStatus`：`state=1`、`capture_time=2`（秒）、`capture_nums=3`（张数）。`state` 为 `0`（待机）或 `8`（设置同步中）算空闲，其余都算相机在忙；`1` 录制中、`4` 拍照中。相机还会用通知 **8208** 主动推同一结构，但推送里是**裸**的，不带外层包装——把这两种形态搞混，读出来永远是"待机"。

一个容易踩的坑：`cmd 4` 启动的是"相机当前拍摄模式下的拍摄"，相机停在拍照模式时按下去拍的是照片。所以 App 的按钮跟的是**相机回报的状态**，不是本地开关；机身键起停也能同步。

### 监视器 / 图传（cmd 8 → 15 → 118 → 1 → 2）

图传不是另开一路 RTSP，而是**复用同一条 TCP 6666 会话**：相机把视频帧当作 UCD2 的 `type=1` 帧塞回来。开流顺序（社区实机验证，第二版起按这个来）：

| 步骤 | 命令 | 正文 | 说明 |
|---|---|---|---|
| 0 | cmd 8 | `08 30 08 0F 08 0B` | **必须带字段**。空正文的 `GetOptions` 拿不到有效回复，相机也不会切进拍摄视图 |
| 1 | cmd 15 | 空 | 读拍摄状态，让相机确认当前模式 |
| — | 等 2 s | — | 相机要真正切进拍摄视图、拉起预览管线；早发 cmd 1 会被吞或回 500 |
| 2 | cmd 118 | `08 05` | 切拍摄视图。相机不在这个视图时开图传没有画面 |
| 3 | cmd 1 | `10 01 20 80 f7 02 38 2b 50 0e 60 01` | `field2=1` 开、`field4=48000` 码率、`field7=43`、`field10=14`、`field12=1` |
| 3' | cmd 1（备用） | `10 01 30 28 38 09 40 01 48 28 50 12` | 相机拒绝上面那套时用：`field6=40 field7=9 field8=1 field9=40 field10=18` |
| 4 | cmd 2 | 空正文 | 关流。**必须发**，否则相机一直编码，发热和耗电都算在你头上 |

媒体帧的内层头是 **9 字节**：`payload[0]` 是子流号（`0x20` = 视频），`payload[1..8]` 是附加信息，`payload[9...]` 才是 Annex-B 码流。子流判断错，会把缩略图当视频喂给解码器。

码流可能是 H.264 也可能是 H.265（不同固件不一样），所以不能用 NAL 类型硬编码去判，得先看参数集：`0x67/0x68` → H.264；`0x40/0x42/0x44`（且头字节最低位为 0）→ H.265。分包按"媒体包即 NAL 对齐"处理，帧边界靠 `first_mb_in_slice` / `first_slice_segment_in_pic_flag` 判定。

**解码与渲染**：自己建 `VTDecompressionSession` 解到 `CVPixelBuffer`，再挂到 `CALayer.contents` —— 不用 `AVSampleBufferDisplayLayer` 直接喂压缩样本，是因为那条路出错全静默（黑屏、`status` 还是 `.unknown`），现场没法判断是"没收到码流"还是"解码挂了"。现在每一步都拿到 `OSStatus` 并写进日志。

**自动重试**：开流后 4 秒没画面就换一套编码参数重开，最多 4 次；4 次都没画面会把现状（包数/子流/编码/坏帧）写进日志。这样不用来回问"到底卡在哪"，一份日志就能看出来。

可达范围（实测，Roll Lock）：

- pitch `-57.3° … +90°`
- yaw 是一段约 293° 的圆弧，约 `-125.4°` 经 ±180/0 到 `-58.5°`，中间是硬停止缺口
- 超过约 75–90 °/s 的绝对角度跳变，固件会限速追赶

## 控制算法

默认走**速度闭环**，不发绝对角度。原因是实测：30 Hz 的 SET_ANGLE 流会被固件当成"起步-停止-起步"，云台照样按发送率抖；而摇杆速度 + 角度读数闭环能压到 1 °/s 以内。

每 1/30 秒：

\[
\dot{\theta}_{cmd} = \omega_{head} + a_{head}\cdot T_{ff} + K_p \cdot \mathrm{deadband}(\theta_{head} - \theta_{cam})
\]

\[
u = \mathrm{clamp}\left(\frac{\dot{\theta}_{cmd}}{k},\ -60,\ 60\right),\quad k_{pan}\approx 0.72\ \text{°/s 每单位}
\]

- \(\omega_{head}\)：300 ms 滑窗最小二乘斜率，单帧差分噪声太大
- \(T_{ff}=0.23\text{ s}\)：电机一阶响应的前馈时域
- \(K_p=4\text{ /s}\)：位置误差修正
- \(u\) 再做 240 单位/秒的斜率限制，避免猛转头把云台一脚踹出去

安全策略（三条都是实测踩出来的）：

1. 姿态超过 200 ms 没更新 → 斜坡收到 0，而不是急停（急停会甩）
2. 角度读数超过 300 ms 没更新 → 立刻发停止，绝不拿旧值继续闭环保
3. 下一步会进入 yaw 缺口或 pitch 上下限 → 该轴直接清零，宁可不跟也不撞机械限位

绝对角度模式留着，适合"定位到某个固定角度"或做对比实验；它的目标会先夹进可达范围，变化小于 0.35° 不发包。

## 验证到哪一步了

已经验证：

- 校验和：真实 GET_OPTIONS 抓包帧自带的 `7c 00 8e 7c` 能对上；`bytes(0..255)*256` 的长流回归值 `0x582A0F28` 对得上
- 分帧：按协议字段重建 GET_OPTIONS，与抓包帧**逐字节相同**；任意切分点都能重组；坏校验和能跳过并恢复
- 命令正文：SET_ANGLE(pitch=10, yaw=30) 与文档手工编码示例一致；MOVE 与社区实现逐字节一致
- 控制律与坐标映射：单元测试覆盖死区、斜率、限位拦截、失效降速、校准后转向符号
- 录制命令：`START_CAPTURE` (`08 01`) / `STOP_CAPTURE` (`10 01`) 字节有单测和 `verify_protocol.py` 双重校验（17/17 通过）；cmd 15 嵌套回复与 8208 裸推送两种形态都有解析测试，计时格式 `mm:ss` / `h:mm:ss` 有断言
- 图传启动：`verify_protocol.py` 用主用参数 + 我们的编码器**逐字节重建**了社区抓包的那条 cmd 1 帧（`LUNA_LIVE_START`），校验和与整帧都相同；备用参数、`cmd 2` 空正文（长度字段必须是 9）也有断言
- 码流组装：H.264 / H.265 判定、参数集分离（不进样本）、关键帧识别、帧边界切分、AVCC 长度前缀、垃圾字节不产帧、`reset()` 清参数集，都有单测
- 编译：GitHub 的 `macos-latest` runner 上 `xcodegen generate` + `xcodebuild -sdk iphoneos` 全绿，产出 arm64、iOS 16+ 的未签名 `.app` 并打包成 `.ipa`
- 产物结构：`Payload/LunaMotion.app` 内含 `LunaMotion`（534 KB，Mach-O 头 `CF FA ED FE` / cpu `0x0100000C` = arm64）、`Info.plist`（bundle id `dev.lunamotion.app`，`MinimumOSVersion 16.0`，Bonjour `_insta360._tcp` 与中文权限说明都在）、`PkgInfo`；无 `_CodeSignature`、无 `embedded.mobileprovision`

没有验证（你跑的时候要盯这几处）：

- **没有上真机**：姿态映射的正负号在实机上可能需要用界面上的两个"反转"开关纠正
- **录制开关没上真机**：`cmd 4` / `cmd 5` 的字节与社区实现一致、状态解析有单测，但相机是否在你那台固件上接受 `mode=1` 还得实测一次。第一次试按「开始录制」后看「相机状态」是不是变成"录制中"，没变就看日志里 `命令 4 被拒绝`
- **监视器没上真机**：开流命令逐字节对上了社区抓包，Annex-B 组装和 H.264/H.265 判定有单测，但"相机回的第一帧是不是 IDR、码流是哪一种编码"只能实机才知道。App 里已经把这两种情况都做成可观察的：画面区上面的小字会显示"等待关键帧"或具体编码 + 分辨率 + fps
- BLE 配对授权没做，`cmd 39` 的请求正文布局未经证实（只发了空正文读回复的 field 1）

## 排查表

| 现象 | 大概率原因 |
|---|---|
| 一直"连接中" | 手机没连相机 Wi-Fi，或系统弹了"允许访问本地网络"被拒 |
| 连上但收不到 greeting | 端口不对（6666），或相机没进拍摄视图 |
| 云台完全不动 | `cmd 118 {1:5}` 没发出去 / 没等待它生效；或授权未通过（看日志） |
| 云台往反方向走 | 打开"反转水平/垂直"；仍不对就改 `AttitudeMapper` 的 `swapAxes` |
| 一动就抖 | 灵敏度调低、死区加大；确认走的是速度模式而不是绝对角度 |
| 转一会儿越来越偏 | 角度读数没回来（`GET_ANGLE` 被限流），把轮询从 10 Hz 降到 5 Hz |
| 靠近某个角度就卡住不动 | 正常，那是 yaw 硬停止缺口，限位保护生效了 |
| 按「开始录制」变成拍照 | 相机在拍照模式，`cmd 4` 拍的是当前模式的产物；先把相机切到录像 |
| 「相机状态」一直是"待机" | 相机没回 cmd 15，或回了裸结构（8208）却被当嵌套解析；看日志有没有"拍摄状态"行 |
| 监视器黑屏、日志有"等待关键帧" | 开流命令到了但码流里没有 IDR；App 每 4 s 自动换参数重开，最多 4 次，把日志发出来看具体卡点 |
| 监视器黑屏、「媒体包」是 0 | 相机压根没推流：多半 cmd 1 被吞/被拒。日志里有 `← cmd 1 回复 …` 和 `打开监视器（第 N 次…）`，看它回了什么 |
| 监视器黑屏、「媒体包」在涨但没帧 | 码流不是我们判定的那种编码，或参数集没凑齐。日志里有 `媒体包#1 …`（十六进制）和 `等参数集：编码 …`，把这段发出来就能定位 |
| 一退到后台画面就没了 | 正常行为，退后台会发 `cmd 2` 关流，防止相机持续编码发热。回前台重新打开监视器即可 |
| 想让我远程看问题 | 监视器区点「复制诊断」，或「日志」区点「导出日志文件」，把 `luna-log.txt` 发过来（同目录还有 `media-sample.bin`，是码流前 1 MB） |

## 许可证与出处

本原型代码按 MIT 使用。协议结论来自以下公开仓库，转载或再分发时请保留出处：

- `xushenghong-web/LunaUltraContrl`（Apache-2.0）
- `JamesWu2023/LunaPods-Studio`（MIT）
- `erik-sutton95/OpenInstaCine`（Apache-2.0）
- `CaptRauti/LunaBridge`、`derrickyau9/insta360-luna-ultra-reverse-engineering`
- `song-pt/Luna-Ultra-Monitor`（Apache-2.0，图传命令与码流分包）、`jerryt92/LunaScope`（图传同链路、关预览发 cmd 2）

非官方项目，与影石（Insta360）无关。云台有机械限位，第一次试机请把灵敏度调到最低、手放近一点随时能停。
