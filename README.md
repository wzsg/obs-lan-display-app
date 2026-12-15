# OBS LAN Display App (Flutter)

配合 [wzsg/obs-lan-display-server](https://github.com/wzsg/obs-lan-display-server) 使用的 OBS 局域网超低延迟全屏副屏手机客户端（支持 Android / iOS）。

## 核心特性

- **mDNS 零配置自动发现 (`bonsoir`)**：打开 App 自动扫描局域网内的 `_obsdisplay._tcp` 桌面服务端，毫秒级自动握手并拉流，全程免输 IP（同时内置 Android 模拟器 `10.0.2.2` 自动探测与手动输入 IP 兜底）。
- **WebRTC 硬件解码全屏播放 (`flutter_webrtc`)**：通过 `WHEP` 协议直接建立局域网 UDP 媒体流，调用手机底层硬件解码器渲染，端到端超低延迟。
- **沉浸式副屏体验**：
  - 自动隐藏系统状态栏与导航条，出画面 2.8 秒后自动收起悬浮 HUD。
  - 开启屏幕常亮防息屏（`wakelock_plus`）。
  - 网络波动或电脑端重启后自动无感重连。
- **后台静默下载与一键更新**：自动检查 GitHub Releases 静态清单 `latest.json`，根据设备 CPU 架构优先在后台静默下载 `arm64-v8a` 精简安装包并流式校验 `SHA256`；下载就绪后在等待页或顶部悬浮栏显示 **“立即更新”** 按钮（播放画面时绝不弹窗遮挡），点击即可直接调起系统安装升级，同时支持在手机端一键触发桌面端热重启更新。

## 手势与操作说明

- **双击屏幕**：在 **等比完整显示 (`Contain`)** 与 **无黑边铺满全屏 (`Cover`)** 之间切换。
- **单击屏幕**：唤出或隐藏顶部半透明悬浮工具栏（包含比例切换、静音/外放切换、锁定横屏/自由旋转、手动指定服务端 IP）。

## 开发与打包

确保已安装 Flutter SDK（3.x+）：

```bash
flutter pub get

# 连接真机或安卓模拟器调试运行
flutter run

# 编译 Android 正式版安装包
flutter build apk --release
```

生成的 APK 位于 `build/app/outputs/flutter-apk/app-release.apk`。
