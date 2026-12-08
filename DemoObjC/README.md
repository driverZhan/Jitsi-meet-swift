# JitsiObjCDemo

纯 Objective-C 宿主，用来验证 LJMeet 的 CocoaPods 集成是否真的“即插即用”：
只依赖 `pod 'LJMeet', :path => '../'`（本地 podspec，vendored `dist/LJMeet.xcframework` +
JS bundle，并自动带上 `JitsiWebRTC` 依赖），不 import 任何 Swift 源码，也不碰本仓库的
SwiftPM target。

覆盖的流程（常规会议式三段布局，全部在同一个 ViewController 里切换）：

1. **配置页**：`bootstrapWithConferenceHost:…` → `connectWithServiceURL:…`；服务器地址、
   XMPP domain、MUC、JWT 都是可编辑输入框，默认指向自建部署，没有回退到公共服务的逻辑。
   **Transport** 可选 `Auto (race both)` / `BOSH` / `WebSocket`：Auto 同时发起 WebSocket 与
   推导出的 BOSH 端点、先连上的胜出；固定 BOSH 或 WebSocket 时，URL 即使写成另一种形式也会
   归一化到所选端点。连接成功后下方才出现 **Disconnect**，其余输入框锁定。
2. **入会前预览页**（全屏黑底，隐藏导航栏）：中间是 16:9 的自拍画布（默认样式
   `fillMode = JitsiCanvasFillModeFit`，整帧可见、不拉伸不裁剪），上方是房间名与 “Joining as …”，下方是圆形
   **麦克风 / 摄像头 / 翻转** 控件和绿色 **Join now** 胶囊按钮；左上角返回箭头回到配置页并关闭
   预览。首次预览会请求系统相机/麦克风权限；任一项被拒绝时只用允许的设备继续，并弹出可跳到
   系统设置的提示。关掉的轨道仍然创建，只是入会前 disable，进房后仍可在控制栏重新打开。预热
   文案明确提示 “Nothing is sent until you join”，此时只采集、不发布；点 **Join now** 复用同一份
   采集入会，不会黑屏重启摄像头。配置页的 **Auto-join after connect** 会先走同一段预览再自动入会。
3. **会议页**（全屏黑底）：
   * **顶栏**：左侧房间名 + `昵称 · N in the room`；右侧计时、**屏幕共享**、**虚拟背景**、日志、参会者五个按钮。计时来自
     `meetingElapsedSeconds` / `meetingRemainingSeconds`：有会议时限时显示剩余时间（≤60 秒转红），
     否则显示自服务端建房时间起的会议时长。
   * **屏幕共享**：顶栏的 `rectangle.on.rectangle` 按钮调用 `startScreenShareWithCompletion:`，
     成功后弹出系统广播面板；生效时按钮变绿、图标填充。详见下面的「屏幕共享」一节。
   * **虚拟背景**：顶栏的 `person.crop.rectangle` 按钮弹出 action sheet：**None** / **Blur** /
     **Choose image…**（`PHPickerViewController`，不需要相册权限）。走 `JitsiSDK` 的
     `setVirtualBackgroundBlurEnabled:completion:` / `setVirtualBackgroundImage:completion:` /
     `clearVirtualBackgroundWithCompletion:`，效果在本机摄像头帧上合成，轨道、sender 与 SDP 都不变；
     按钮在生效时变绿，`accessibilityValue` 是当前的 `virtualBackgroundMode`
     （`none`/`blur`/`image`）。模拟器没有摄像头画面，这里只能验证调用与状态；成片效果要看真机。
   * **画廊**：自适应网格铺满顶栏与控制栏之间的区域，每格固定 16:9；算法从 1 列开始取“能放下
     全部参会者的最少列数”，行与列都居中，少量参会者时不会强行拉伸到整屏。
   * **底部控制栏**：Mute / Camera / Flip / 音频路由 / Record（本地录制）/ Screen（ReplayKit
    屏幕录制，真机）/ 红色 Leave。录完的文件落在 app 容器的 `Library/Caches/`，同时尝试写入相册。
    **Audio: …** 显示当前真实输出
     路由（`receiver`/`speaker`/`headphones`/`bluetooth`/`carPlay`），点击在 receiver 与 speaker
     之间切换；外接耳机/蓝牙/CarPlay 连接时仍由系统优先，路由变化通过
     `jitsiDidChangeAudioOutputRoute:` 回调刷新按钮并写入日志。**Leave** 离会并断开，回到配置页。
4. **画布网格**：本机画布始终在第一位，且与预览页共用同一个 `localCanvasView`——入会时
   把同一个 view 从预览宿主移到本机格子，采集不中断。远端画布按加入顺序追加，来自
   `jitsiDidJoinRemoteCanvas:participantID:displayName:` 交付的 `UIView`，离开时由
   `jitsiDidLeaveRemoteParticipant:` 移除；重连后重复下发的画布会先清掉旧 tile 再挂载。
   所有画布都是 16:9 且默认用 `defaultCanvasStyle.fillMode = JitsiCanvasFillModeFit`（`resizeAspect`）渲染：
   整帧可见，既不拉伸也不裁剪，非 16:9 的画面在画布内留黑边；格子带 1pt 淡描边，模拟器上
   没有摄像头画面时黑底格子也能看出边界。本机画布通过
   `setCanvasStyle:forParticipant:@"local"` 单独调大了头像（72pt、右上角）与名称字号（15pt），
   远端保持默认样式——这就是逐画布设置的示例。摄像头关闭时画布显示头像占位 + 昵称 + 静音/电平条。
5. **参会者面板**：右上角 **参会者** 按钮弹出 page sheet（medium / large 两档）。本地行 +
   `participants` 每一行显示昵称、麦克风/摄像头开关状态、4 格麦克风电平条；该参与者正在说话时
   整行变绿。数据来自 `audioLevels()` 与可选回调 `jitsiDidUpdateAudioLevels:`，加入/离开/静音
   事件由 `jitsiDidReceiveEvent:payload:` 刷新。
6. **日志面板**：右上角 **日志** 按钮弹出的等宽字体窗口，保留有上限的会话日志（连接、预览、
   入会、媒体、画布与事件），音频电平/统计这类高频事件已过滤；**Done** 关闭。
7. **状态与事件**：`JitsiSDKDelegate` 的 `jitsiDidChangeState:` 驱动按钮与页码切换（配置 →
   预览 → 会议），`jitsiDidReceiveEvent:payload:` 把房间事件写进日志。
8. **生命周期**：前后台切换通过 `setAppActive:` 交给 SDK 的自动重连逻辑。

## 屏幕共享（startScreenShare）

和「Screen」（ReplayKit 本地屏幕录制）不是一件事：屏幕共享把本机画面作为 desktop track
发布进会议。iOS 不允许 app 直接开始广播，所以流程是「先建轨道，再让用户启动系统广播」：

1. 点顶栏 **Share** → `startScreenShareWithCompletion:` 创建 desktop track 并 attach 到
   房间，成功后弹出广播面板（`RPSystemBroadcastPickerView`，预选本工程的扩展）；
2. 面板里选 **Jitsi ObjC Broadcast** → **Start Broadcast**：系统启动
   `BroadcastExtension/SampleHandler.swift`，扩展把视频帧写进 App Group
   `group.com.jitsi.meetsdk` 的 socket，宿主 app 收到后交给 libwebrtc；
3. 再点 **Share** → `stopScreenShare`（只摘下轨道）；系统广播要从控制中心/广播控件里停，
   iOS 没有程序化停止的 API。SDK 不监听扩展进程，广播停掉后轨道仍在（`isScreenSharing`
   保持为真），所以结束共享要以 app 里的 Share 按钮为准，再在系统里停广播。

工程侧要求：

* `JitsiObjCDemo.entitlements` 与 `BroadcastExtension/BroadcastExtension.entitlements`
  带同一个 App Group；真机签名用的 provisioning profile 也要勾选该 App Group。
* 扩展 target 由 `project.yml` 生成（`JitsiBroadcastExtension`，随 app 嵌入），直接链接
  `dist/LJMeet.xcframework`，并把 `Pods/JitsiWebRTC/WebRTC.xcframework` 嵌入、签名到 appex：
  LJMeet 的 Swift module 编译期依赖 WebRTC module，而 SwiftPM 静态库按 module 整体成一个
  object，用到 `ScreenShareBroadcastSender` 就会带上 WebRTC 引用。
* socket 文件名改成 **`js.sock`**（`Sources/ScreenShareConfig.swift` +
  `BroadcastExtension/SampleHandler.swift` 两处一致）。SDK 默认的 `jitsi-broadcast.sock`
  会让真机路径正好 104 字节，而 `ScreenShareReceiver` 要求 `< 104`（`sockaddr_un.sun_path`），
  所以默认值在真机上必然报 “socket path is too long”。改成短名后约 91 字节。
* 点 Share 前会先跑一遍预检（App Group 容器、socket 路径长度、appex 是否内嵌），失败时直接
  把真实原因写进日志并弹窗，不再落到 lib 的 “User canceled screen sharing prompt”。

限制：

* **iOS 27+ 走 ScreenCaptureKit**（需用 Xcode 27 构建）：`startScreenShareWithCompletion:`
  自己弹系统内容共享选择器，demo 检测到 `JitsiSDK.usesSystemScreenSharePicker` 为真时跳过
  App Group 预检和自己的广播面板；系统面板里的确认点仍需用户完成。Info.plist 已声明
  `NSScreenCaptureUsageDescription`，后台共享再给宿主加 `UIBackgroundModes: screen-capture`。
* **屏幕共享只能在真机验证**。模拟器的 App Group 容器路径约 170 字节，远超 `sun_path` 的
  103 字节上限，`startScreenShare` 一定失败（预检会直接拦下）；也没有广播扩展可跑。
* 日志里出现 `Server reported: User canceled screen sharing prompt`：lib-jitsi-meet 把所有
  `getDisplayMedia` 失败都改写成这一句，真实原因被吞掉。看紧邻的
  `startScreenShare blocked — …`（预检）或 Xcode console 里的 `[jitsi-js:*]` 输出。
* `dist/LJMeet.xcframework` 模拟器切片里的 `x86_64-apple-ios-simulator.swiftmodule` 实际是
  arm64 产物，x86_64 模拟器构建无法 `import LJMeet`。因此扩展与 `ScreenShareConfig.swift`
  在 `#if arch(x86_64) && targetEnvironment(simulator)` 下退化为占位实现，arm64 模拟器与
  真机走真实实现。要彻底去掉这个分支，用当前 Xcode 重跑 `./Scripts/build-xcframework.sh`。
* 扩展进程会加载 WebRTC（11 MB）——这是 `ScreenShareBroadcastSender` 与媒体栈同处一个
  LJMeet object 的代价。真机广播若被系统因内存杀掉，需要 SDK 侧拆出独立的轻量 sender 库。

## 启动参数（脚本/自动化）

界面里能填的入口参数也支持 launch environment，方便 `simctl` 无 UI 驱动：

| 变量 | 作用 |
| --- | --- |
| `JITSI_DEMO_URL` | service URL（如 `wss://host:8443/xmpp-websocket`） |
| `JITSI_DEMO_TRANSPORT` | `auto`（默认，竞速 WebSocket + BOSH）/ `bosh` / `websocket` |
| `JITSI_DEMO_DOMAIN` / `JITSI_DEMO_MUC` | XMPP domain / MUC |
| `JITSI_DEMO_TOKEN` | JWT，留空即匿名/访客登录 |
| `JITSI_DEMO_ROOM` / `JITSI_DEMO_NAME` | 房间名 / 显示名 |
| `JITSI_DEMO_AUTO_CONNECT=1` | 启动后自动连接，连接成功即打开本机预览（仍停在本机，不发布） |
| `JITSI_DEMO_AUTO_JOIN=1` | 预览就绪后自动入会；若遇到等候室或密码则停下等界面处理 |
| `JITSI_DEMO_AUDIO=0` / `JITSI_DEMO_VIDEO=0` | 预览开关的初始值：入会时以静音麦克风/摄像头加入（轨道仍会创建） |
| `JITSI_DEMO_UNMUTE_AFTER_JOIN=1` | 入会后 8 秒自动打开麦克风与摄像头，验证静音入会仍可恢复 |
| `JITSI_DEMO_AUDIO_ROUTE=receiver` / `speaker` | 入会后 3 秒请求一次内置音频路由，日志里对比“请求的”和“实际的”路由 |
| `JITSI_DEMO_CUSTOM_ADM=1` | 连接前打开自建 ADM（`JitsiSDK.useCustomAudioDevice`，对应配置页同名开关）；改变后需重启 app |
| `JITSI_DEMO_RECORD_SECONDS=10` | 入会后 2 秒开始本地录制，录满 N 秒自动停止，日志里打出 `recording file: <path>` |
| `JITSI_DEMO_SCREEN_SECONDS=10` | 入会后 4 秒开始屏幕录制（ReplayKit，真机专用），**从真正开始录的那刻**计时 N 秒后停止；日志里打出 `screen recording saved: <path>` |
| `JITSI_DEMO_RECORD_DIR=/path/to/dir` | 录制产物改写到指定目录（默认 `Library/Caches`）；文件名固定为 `<会议ID>-<recording\|screen>-<yyyyMMdd-HHmmss>.mov`（关闭分片时为 `.mp4`）。分片录制在录制期间就用这个最终名写盘，强杀后文件可直接打开；启动时会打印上次残留的 `.part`（只来自关闭分片的录制或旧版本） |
| `JITSI_DEMO_MIN_FREE_MB=500` / `JITSI_DEMO_LOW_WATER_MB=400` | 覆盖磁盘阈值（`JitsiSDK.recordingStorageLimits`），并关掉按码率缩放：可用空间低于 `MIN_FREE_MB` 时拒绝开始，低于 `LOW_WATER_MB` 时录制自停。用来在没写满的手机上验证“空间不足自动停止并回调” |
| `JITSI_DEMO_RECORD_QUALITY=balanced` | 录制画质预设（`JitsiSDK.recordingQuality`）：`fidelity` = H.264 6 Mbps @24 fps（老默认），`balanced` = H.264 High 3.5 Mbps @15 fps（默认），`efficiency` = HEVC 3.5 Mbps @15 fps（设备编不了 HEVC 时自动回退 H.264，日志里有一行 `falling back to H.264`）。启动日志会打印最终取值 |
| `JITSI_DEMO_SCREEN_SHARE=1` | 入会后 4 秒调用 `startScreenShare` 并弹出广播面板；模拟器只能验证调用/状态，画面要真机跑广播 |
| `JITSI_DEMO_MERGE_SCREEN=1` | 远端屏幕共享改成"顶掉摄像头、每人一个画面"；默认是分开两个画面（`<名字>` + `<名字> 的屏幕`） |
| `JITSI_DEMO_BACKGROUND=blur` | 入会 3 秒后打开默认模糊虚拟背景，日志打印 `virtual background → blur`；验证原生帧处理链路不需要点按钮 |
| `JITSI_DEMO_SHEET=people` / `logs` | 入会后 2 秒自动弹出参会者或日志面板（验证 sheet 与截图） |
| `JITSI_DEMO_AUTO_LEAVE=1` | 入会后 8 秒自动点 Leave，验证回到配置页的收尾流程 |

```bash
SIMCTL_CHILD_JITSI_DEMO_AUTO_CONNECT=1 \
SIMCTL_CHILD_JITSI_DEMO_AUTO_JOIN=1 \
SIMCTL_CHILD_JITSI_DEMO_ROOM=demo-room \
xcrun simctl launch <device> org.jitsi.swift.objc.demo
```

`/tmp/objc-demo-joined.png` 这类截图即由上述方式产出：连接失败时界面会停在
`connect failed: …` 错误行，不会继续入会。

## 生成与运行

```bash
cd DemoObjC

# 1) 生成 Xcode 工程（framework 与 bundle 由 CocoaPods 注入，工程里不再手动引用 dist/）
xcodegen generate

# 2) 安装 LJMeet（本地 podspec）与 WebRTC（需要网络；pod 版本与 dist/WebRTC-LICENSE.txt 一致）
pod install

# 3) 打开 workspace
open JitsiObjCDemo.xcworkspace
```

命令行构建：

```bash
xcodebuild -workspace DemoObjC/JitsiObjCDemo.xcworkspace \
  -scheme JitsiObjCDemo \
  -destination 'platform=iOS Simulator,name=iPhone 16,OS=18.6' \
  CODE_SIGNING_ALLOWED=NO build
```

## 工程关键点

* LJMeet 由 `Podfile` 的 `pod 'LJMeet', :path => '../'` 集成：vendored 的
  `dist/LJMeet.xcframework` 是静态框架，只链接不嵌入；`dist/LJMeet_LJMeet.bundle` 经
  podspec 的 `s.resources` 自动进 app 的 Copy Bundle Resources（否则 SDK 找不到 JS
  运行时会在启动时 `fatalError`）。
* `JitsiWebRTC` 是唯一的动态框架，由 CocoaPods 负责 Embed & Sign。
* 使用 **UIScene 生命周期**（`Info.plist` 的 `UIApplicationSceneManifest` + `SceneDelegate`）：
  iOS 26+ 运行时会对仍用旧 `AppDelegate.window` 生命周期、且用新 SDK 链接的 app 直接 trap——
  停在 `main` 的 `EXC_BREAKPOINT`，日志是
  `_UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption` /
  “UIScene life cycle is required for apps built with this SDK”。窗口由 `SceneDelegate` 创建，
  `AppDelegate` 只保留启动回调。
* `JitsiWebRTC` 是唯一的动态框架，由 CocoaPods 负责 Embed & Sign。
* 应用本身是 Objective-C，但保留了 `Sources/SwiftRuntimeAnchor.swift` 这一个空 Swift 类型：
  SDK 是 Swift 静态框架，纯 ObjC target 不会配置 Swift 运行时链接与拷贝，链接时会报
  `auto-linked library 'swiftCompatibility56'`。“混合”target 才会带上这些设置
  （`ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES = YES`）。
* `Podfile` 里的 `post_install` 把 `JitsiWebRTC` 的部署版本从 podspec 声明的 iOS 12 提到 15，
  否则 Xcode 27 直接拒绝构建。
* 默认自建参数（全部可在界面里改，取自部署的 `config.js`）：
  * Service URL：`wss://tmeeting.maesgroup.com:8443/xmpp-websocket`
    （同一 host 的 `https://tmeeting.maesgroup.com:8443/http-bind` 也可用，直接改输入框即可）
  * XMPP domain：`meet.jitsi`
  * MUC：`muc.meet.jitsi`

## 常见现象

* Xcode 里启动停在 `main` 的 `EXC_BREAKPOINT`：构建 SDK 与运行时不低于 iOS 26，而 app 未采用
  UIScene 生命周期。本工程已带 `UIApplicationSceneManifest`；如果你的宿主仍是旧
  `AppDelegate.window` 写法，照 `Sources/SceneDelegate.m` 迁移即可。
* `requiresPassword`：房间有密码，填好密码后再点一次 **Join**，不需要重连。
* `isWaitingInLobby`：members-only 房间已自动敲门，等主持人放行；`isWaitingForHost` 表示等主持人开房。
* 模拟器没有摄像头画面：预览和远端画布会显示黑底 + 昵称/静音图标/电平条，这是模拟器采集限制；
  真机上画布会显示真实画面，比例仍按 16:9 留边不裁剪。
* 日志里出现 `connect failed`：先确认 service URL 的 scheme（`wss`/`https`）与端口，以及部署是否
  允许匿名登录（自建通常要求主域登录 + `guest` 域）。
