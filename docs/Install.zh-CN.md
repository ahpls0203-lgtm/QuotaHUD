# QuotaHUD 3.1.1｜Mac 安装和使用

[下载 Apple 芯片版 DMG](https://github.com/ahpls0203-lgtm/QuotaHUD/releases/download/v3.1.1/QuotaHUD-3.1.1-macOS-arm64.dmg) · [完整校验清单](https://github.com/ahpls0203-lgtm/QuotaHUD/releases/download/v3.1.1/SHA256SUMS.txt)

## 先确认机型

在苹果菜单中打开“关于本机”。本包适用于 Apple 芯片（M 系列）、macOS 12 或更高版本，不适用于 Intel Mac 或 Windows。最低系统版本取自构建目标，未逐个系统实测。

从 https://github.com/ahpls0203-lgtm/QuotaHUD/releases/tag/v3.1.1 下载 QuotaHUD-3.1.1-macOS-arm64.dmg 和 SHA256SUMS.txt。普通用户只需安装 DMG。Source code 为原版本源码，Packaging-Source.zip 包含本次镜像使用的打包源码及构建说明。

## 核对文件并安装

1. 如果文件在“下载”目录，打开终端，逐行执行下面的命令。下载到了其他目录时，请先切换到对应位置。

```sh
cd "$HOME/Downloads"
shasum -a 256 "QuotaHUD-3.1.1-macOS-arm64.dmg"
hdiutil verify "QuotaHUD-3.1.1-macOS-arm64.dmg"
```

2. 核对摘要和清单中同名文件的 64 位 SHA-256 是否完全相同。镜像验证检查磁盘映像自身。两者都不能替代发布者身份验证。来源存疑、摘要不符或系统报告损坏、恶意软件时，请停止。
3. 退出旧版，双击 DMG，将 QuotaHUD.app 拖到 Applications（应用程序），推出磁盘映像，再从“应用程序”打开。不要直接从镜像运行。
4. 本包使用本机 ad-hoc 签名，没有 Apple Developer ID 分发签名或 Apple 公证，不需要安装作者证书。macOS 可能阻止首次打开。若仅提示无法验证开发者，只有在确认来源、理解风险且组织策略允许时，才考虑按 Apple 的单应用流程处理。不要关闭 Gatekeeper，不要清除隔离属性。官方说明见 https://support.apple.com/zh-cn/102445 。

可选检查安装后的本地签名完整性。成功时通常无输出，不能据此判断开发者身份。

```sh
codesign --verify --deep --strict "/Applications/QuotaHUD.app"
```

## 准备额度来源

已内置 Python 3.12 和本地采集服务。无需自行安装 Python、Swift 或 Xcode。官方 CLI 和账号不随包分发。仅安装并登录自己使用的平台即可，先在同一 Mac 用户的终端确认它能正常工作。

- Codex 使用官方 Codex CLI，检查 `command -v codex` 和 `codex --version`。使用 ChatGPT 账号登录，确认该账号能返回额度窗口。仅有 API Key 时可能没有订阅额度。官方说明见 https://developers.openai.com/codex/cli/ 。
- Antigravity 使用提供 `agy usage --json` 的官方 CLI。检查 `command -v agy` 和 `agy usage --json`，确认登录及额度有效。不要分享完整输出。
- Finder 启动的 App 不一定获得终端的 PATH。支持 ~/.local/bin、~/.npm-global/bin、~/.bun/bin、~/.cargo/bin、/opt/homebrew/bin 和 /usr/local/bin 等位置。仅安装桌面应用并不一定有可用命令。使用 Node 版 CLI 时还需其运行环境。

## 看懂菜单栏

- 单击展开，双平台时左侧为 Antigravity，右侧为 Codex。出现一张卡时，表示当前只有一个平台返回有效窗口。判断依据为实际读数，并不直接查询付费订阅状态。
- “周”和“5h”是剩余额度。0% 是有效值。将指针停在进度行上查看重置时间，停在统计数字上查看详细用量。今日与近 7 天只按本机记录估算，跨设备账单可能不同。
- 右键可立即刷新、固定窗口或退出。弹窗内可用 ⌘R 刷新、⌘P 固定。固定后可拖动，⌘W 收起。未固定时按 Esc 收起。
- 本机服务约每 15 秒刷新缓存，实际 CLI 查询有节流。更新失败时可能继续显示旧值，请一并检查状态和时间。

## 排查和隐私

两边都没有数据时，先查 CLI 登录、路径和网络，再退出其他版本并重新启动。服务只监听本机 127.0.0.1 的 8148 端口。不要把该端口转发到外网。不要结束不认识的进程来腾端口。

订阅查询通过各自的 CLI 进行。用量统计在本机读取会话记录，缓存位于 ~/Library/Caches/local.legion.quotahud，日志位于 ~/Library/Logs/QuotaHUD。同机程序可能读取本地汇总信息。反馈问题请隐藏账号信息和用量，勿上传登录文件、会话或完整日志。

升级时退出旧应用再替换。卸载时从右键菜单退出并将应用移入废纸篓。删除应用不等于注销 CLI。不要删除 ~/.codex 或 ~/.gemini。

## 更新说明

3.1.1 在 3.1.0 固定双卡基础上按有效窗口自动收为单列、单卡。断网保留已有读数，两个平台都不可用时保留诊断入口。DMG 额外包含独立运行时。Codex.png 和 Antigravity.png 为原生面板模拟读数，未用两个独立单订阅账号做实机认证。

## 界面预览

![仅 Codex](codex.png)
![仅 Antigravity](antigravity_gemini.png)

## 本版安装包 SHA-256

- `QuotaHUD-3.1.1-macOS-arm64.dmg`

  `503472433f8bde7f4d23bb1ddef8023f1aa1a472ae4448e21b205db1d0c8b9c6`
