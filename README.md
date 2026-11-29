# NyaRemoteControl for macOS

NyaRemoteControl 的原生 macOS 版：单一合并应用，包含**控制端（Client）**与**被控端（Host）**，支持 macOS 13.0 (Ventura)+。

## 架构

- **Rust 核心层** (`rust/nya-macos-core`, `rust/nya-host-core`, `rust/nya-host-daemon`)：复用 `../common` 的 `nya-proto`、`nya-transport`、`nya-jitter`，负责 QUIC/TCP 传输、配对、多窗口视频帧路由、文件与共享文件夹协议，以及 `LaunchDaemon` 后台守护进程。
- **Swift / AppKit 原生层** (`macos/App`, `macos/NyaMacCore`, `macos/HostAgent`)：
  - 主界面通过 `WKWebView` 复用 `../common/web`（Svelte 5）
  - 控制端：`VideoToolbox` 硬解（H.264 / HEVC / AV1 / HDR10 / 4:4:4）+ `Metal` 零拷贝渲染 + `AudioToolbox` Opus 音频 + `GameController` 手柄 + `NSPasteboard` 剪贴板（文字/DIB图片/文件）+ CUPS 打印
  - 被控端：`ScreenCaptureKit` 截屏与系统声音 + `VideoToolbox` 硬件编码 + `CoreGraphics` 键鼠注入 + `CGVirtualDisplay` 虚拟显示器 + 隐私屏遮罩/本地键鼠屏蔽 + `LaunchDaemon`/`LaunchAgent` 服务配置

## 构建与测试

支持直接使用 Apple CommandLineTools（`swift` + `cargo` + `node`），也提供 `project.yml` 供 XcodeGen / Xcode 使用：

```bash
# 运行 Rust 工作区与 QUIC 回环集成测试
cargo test --workspace

# 运行 Swift 单元测试（键位映射、DIB 图片编解码、Annex-B 解析、FFI 互调）
swift test

# 构建并打包 dist/NyaRemoteControl.app
chmod +x scripts/build-app.sh
./scripts/build-app.sh
```
