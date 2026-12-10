# NyaRemoteControl for macOS

NyaRemoteControl 的原生 macOS 版：一个应用两种用法，既能**远程控制别的电脑（Windows / macOS）**，开启“允许远程控制本机”后也能**让别人远程控制这台 Mac**，支持 macOS 13.0 (Ventura)+。

## 架构

- **Rust 核心层** (`rust/nya-macos-core`, `rust/nya-host-core`, `rust/nya-host-daemon`, `rust/nya-server`)：
  - 复用 `../common` 的 `nya-proto`、`nya-transport`，负责 QUIC (UDP + TCP 隧道) 传输、TLS/TCP 高速文件通道 (`FileChannel`)、配对鉴权与配对二维码生成、自适应码率 (ABR) 与 Reed-Solomon FEC 视频数据报、多客户端观看与接管、本地 WebDAV 访达共享文件夹挂载桥接、CUPS 打印假脱机监控，以及 `LaunchDaemon` 后台服务管理与 `nya-server` 终端命令行工具。
- **Swift / AppKit 原生层** (`macos/App`, `macos/NyaMacCore`, `macos/HostAgent`)：
  - 主界面通过 `WKWebView` 复用 `../common/web`（Svelte 5），支持 **Touch ID 指纹 / 密码解锁管理权限**（关闭主窗口缩回菜单栏自动重新上锁）与系统权限（屏幕录制 / 辅助功能）向导。
  - **控制端**：`VideoToolbox` 硬解（H.264 / HEVC / AV1 / HDR10 / 4:4:4）+ `Metal` 零拷贝渲染 + `AudioToolbox` Opus 音频与麦克风 + `GameController` 手柄（含震动）+ 双向剪贴板（文字 / DIB 图片 / 文件粘贴）+ CUPS 远程打印。
  - **被控端** (`NyaHostAgent.app` + `nya-host-daemon`)：`ScreenCaptureKit` Retina 多屏与 48kHz 系统声音采集 + `VideoToolbox` 硬件编码（H.264 / HEVC / AV1 / 4:4:4 / Main10 HDR10）+ 60Hz 远程硬件鼠标指针形状流 + `CoreGraphics` 完整键鼠注入（拖拽、侧键、相对鼠标、修饰键、`Ctrl/Command` 互换、断开自动防卡键）+ `CGVirtualDisplay` 1–4 块虚拟显示器（跟随窗口动态调分辨率、断开 15 秒自动恢复）+ 隐私屏（全黑遮罩 + 物理屏幕背光归零与恢复 + `CGEventTap` 本地键鼠屏蔽）+ BlackHole 虚拟麦克风播放 + 共享文件夹自动挂载至访达。

## 命令行管理 (`nya-server`)

开启远程控制后自动创建 `/usr/local/bin/nya-server` 软链接，支持在终端或 SSH 中管理被控服务：

```bash
sudo nya-server install          # 安装并启动后台服务（锁屏、未登录界面均可远控）
nya-server status                # 查看服务运行状态、监听端口、当前连接与最近事件
sudo nya-server pair [--reset]   # 查看或重置配对码
sudo nya-server clients          # 查看或移除已配对客户端（--remove <指纹前缀>）
sudo nya-server config           # 查看或修改设置（如 --set swap_cmd_ctrl=true）
sudo nya-server disconnect       # 断开当前远程连接
nya-server diag                  # 运行硬件、编码器与系统权限全面诊断
sudo nya-server uninstall        # 关闭远程控制并卸载服务（加 --purge 同时清除配对信息）
```

## 构建与测试

```bash
# 1. 运行全部 Rust 单元测试、WebDAV 挂载测试与 QUIC 全链路回环集成测试
cargo test --workspace

# 2. 构建并运行 Swift 编解码与 FFI 自动化测试
swift run nya-mac-tests

# 3. 完整打包 dist/NyaRemoteControl.app（含内置 NyaHostAgent.app、nya-host-daemon、nya-server）
./scripts/build-app.sh
```
