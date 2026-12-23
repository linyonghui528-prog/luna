# LunaMotion — iPhone 体感控制影石 Luna Ultra 云台（最小原型）

用 iPhone 的姿态（CoreMotion）直接控制 Insta360 Luna Ultra 的云台俯仰和水平转动。举着手机转向哪边，云台就转过去。外加一个录制开关（开始 / 停止，带相机回报的状态和秒表）。

这是一个**协议字节已核对、已在 GitHub 的 macOS runner 上编译通过、但还没上真机跑过**的原型，不是成品 App：BLE 配对授权、图传监看、相册浏览都没有做。

现成产物：`LunaMotion-unsigned.ipa`（137 KB，arm64，iOS 16+，未签名，无描述文件），用 Sideloadly / AltStore 用自己的 Apple ID 重签即可装机。

## 为什么是这套结构

GitHub 上没有现成的"iPhone 陀螺仪 → Luna Ultra"仓库。现有项目分三类，本原型各取一部分：

| 来源 | 拿走了什么 |
|---|---|
| `xushenghong-web/LunaUltraContrl` | UCD2 协议细节、cmd 226 三个动作、可达范围实测值、体感该走"摇杆"而不是"绝对角度"的结论 |
| `JamesWu2023/LunaPods-Studio` | 姿态 → 云台的控制律形状（角速度 + 加速度前馈 + 位置误差）、失效即停的安全策略 |
| `erik-sutton95/OpenInstaCine` | 真实抓包帧夹具，用来把校验和与分帧钉死 |
| `apatassini/Insta360luna` | 录制命令（cmd 4 / 5 的正文形态）、cmd 15 状态字段（state / 秒数 / 张数）与 8208 推送 |

## 目录

```
LunaMotion/
├── App/                          SwiftUI App（连接、开关、灵敏度、遥测、日志）
│   ├── AppModel.swift            30 Hz 出指令 / 10 Hz 读角度
│   ├── ContentView.swift
│   ├── LunaMotionApp.swift
│   ├── MotionSource.swift        CoreMotion 封装
│   └── Info.plist                本地网络 + 运动权限说明
├── Core/                         纯 Swift 包（可在 Mac 上跑测试，不含 UIKit）
│   ├── Package.swift
│   ├── Sources/LunaMotionCore/
│   │   ├── UCD2.swift            分帧 + 校验和 + 粘包重组
│   │   ├── ProtobufWire.swift    只够用的 protobuf 读写
│   │   ├── LunaCommands.swift    cmd 226 正文、回复解析、可达范围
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

进 App 后的顺序：连上 → 「录制」区确认「相机状态」是"待机" → 要录像就先在相机上切到录像模式 → 点「开始录制」（按钮会变成红色「停止录制」，右侧跟秒表走）→ 再开体感推云台。录完点「停止录制」。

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

31 个测试，当前全通过（含录制命令体、录制状态两种解析形态、计时格式、云台回复字段编号）。CI 里这一步设了 `continue-on-error`，看"绿勾"不算数，要翻日志末尾的 `Executed 31 tests, with 0 failures`。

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
- 录制命令：`START_CAPTURE` (`08 01`) / `STOP_CAPTURE` (`10 01`) 字节有单测和 `verify_protocol.py` 双重校验（13/13 通过）；cmd 15 嵌套回复与 8208 裸推送两种形态都有解析测试，计时格式 `mm:ss` / `h:mm:ss` 有断言
- 编译：GitHub 的 `macos-latest` runner 上 `xcodegen generate` + `xcodebuild -sdk iphoneos` 全绿，产出 arm64、iOS 16+ 的未签名 `.app` 并打包成 `.ipa`
- 产物结构：`Payload/LunaMotion.app` 内含 `LunaMotion`（534 KB，Mach-O 头 `CF FA ED FE` / cpu `0x0100000C` = arm64）、`Info.plist`（bundle id `dev.lunamotion.app`，`MinimumOSVersion 16.0`，Bonjour `_insta360._tcp` 与中文权限说明都在）、`PkgInfo`；无 `_CodeSignature`、无 `embedded.mobileprovision`

没有验证（你跑的时候要盯这几处）：

- **没有上真机**：姿态映射的正负号在实机上可能需要用界面上的两个"反转"开关纠正
- **录制开关没上真机**：`cmd 4` / `cmd 5` 的字节与社区实现一致、状态解析有单测，但相机是否在你那台固件上接受 `mode=1` 还得实测一次。第一次试按「开始录制」后看「相机状态」是不是变成"录制中"，没变就看日志里 `命令 4 被拒绝`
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

## 许可证与出处

本原型代码按 MIT 使用。协议结论来自以下公开仓库，转载或再分发时请保留出处：

- `xushenghong-web/LunaUltraContrl`（Apache-2.0）
- `JamesWu2023/LunaPods-Studio`（MIT）
- `erik-sutton95/OpenInstaCine`（Apache-2.0）
- `CaptRauti/LunaBridge`、`derrickyau9/insta360-luna-ultra-reverse-engineering`

非官方项目，与影石（Insta360）无关。云台有机械限位，第一次试机请把灵敏度调到最低、手放近一点随时能停。
