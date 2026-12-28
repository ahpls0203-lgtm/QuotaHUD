# QuotaHUD 3.1.1

[下载 Apple 芯片版 DMG](https://github.com/ahpls0203-lgtm/QuotaHUD/releases/download/v3.1.1/QuotaHUD-3.1.1-macOS-arm64.dmg) · [图文安装与使用教程](docs/Install.zh-CN.md) · [更新说明](https://github.com/ahpls0203-lgtm/QuotaHUD/releases/tag/v3.1.1) · [SHA-256](https://github.com/ahpls0203-lgtm/QuotaHUD/releases/download/v3.1.1/SHA256SUMS.txt)

macOS 12+，已内置 Python。请另外登录所需平台的官方 CLI。 本机签名，未经 Apple 公证。

DMG 使用的构建源码见 [Packaging-Source.zip](https://github.com/ahpls0203-lgtm/QuotaHUD/releases/download/v3.1.1/Packaging-Source.zip)。下文的源码构建步骤针对原版本。

macOS 原生菜单栏展示反重力 Gemini 与 Codex。单击展开可用平台的卡片，悬停额度行看重置时刻，悬停统计数字看精确数。右键或键盘操作支持刷新（⌘R）、固定为可拖动的悬浮窗（⌘P）和退出（⌘Q）。Esc 收起未固定弹窗，⌘W 可收起固定弹窗。

只有一个平台返回有效额度时，菜单栏和展开面板自动收起另一栏。以下为模拟数据生成的原生面板。

| 仅 Codex | 仅 Antigravity |
| --- | --- |
| ![Codex 单卡](docs/codex.png) | ![Antigravity 单卡](docs/antigravity_gemini.png) |

## 额度和用量

- 双平台时菜单栏左侧为反重力，右侧为 Codex。按实际窗口时长区分周与 5 小时。单周订阅下方标注 Codex，双窗口时直接显示两行百分比。读不到新结果时保留上一次的额度并提示失败。
- 只用本机已登录的官方后台命令 agy usage --json 和 codex app-server 读取额度。每 15 秒查询本地缓存，Codex 外部查询间隔至少 60 秒，反重力空闲时 5 分钟、有本机用量变化时可提前到 1 分钟。手动刷新可立即查询。服务仅监听 127.0.0.1。
- 本地今日与含今天在内的近 7 个自然日按本机时区计算。统计覆盖当前机器的本地会话，含子会话和缓存读取。会话数按期间有正用量的不同会话去重。本机统计与订阅账户的跨设备计费口径可能不同。
- 反重力统计读取桌面端和 CLI 的会话 SQLite 步骤用量元数据，包含该软件记录的各类调用，推理不二次累加。无可读记录时隐藏。Codex 读取 sessions 和 archived_sessions 的用量事件，活动文件增量读取，大归档逐条核对回落和重复记录。首次建立本机索引时只保存匿名标识、时间和计数到应用缓存目录，后续复用未变的归档。外置链接缺索引时异步补读，期间标注部分用量，未读取到的记录不作估算。仅读取，不写回源文件。
- 没有单独的多平台看板、WebKit、设置写入和其他平台采集。/api/quota.json 提供两个平台的原始状态，/api/agy.json 继续提供既有的反重力双池只读接口，保留外部工具兼容性。旧版配置文件未删除。

## 验证与构建

需要 macOS 12 或更高版本、Xcode Command Line Tools 和 Python 3.11+。安装并登录要查看的官方 CLI（`codex` 或 `agy`）。仅一个平台返回有效额度时，菜单栏和详情都只显示该平台。额度为零仍显示。短暂断网时保留上次读数并标记失败。两边均无数据时保留诊断入口。显示依据是 CLI 返回的额度窗口，无法直接判断是否付费。这里的单窗口与双窗口指同一平台的额度周期。

```sh
bash tests/run.sh
bash shell/build.sh --selftest
open shell/dist/QuotaHUD.app
```

构建只写入项目内的构建目录，使用本机临时签名。可手动将生成的 app 放入“应用程序”。请勿同时启动多个版本。遇到两个来源都不可用，先确认本机 CLI 已完成登录、Python 路径可被应用找到，且本地端口 8148 空闲。

## 隐私

本工具由社区独立开发。查询额度由官方 CLI 按其登录状态处理。统计在本机计算，本地回环接口无需认证，同机进程可读取汇总数据。请勿转发端口。反馈问题时不要粘贴会话原文、账号信息、登录文件或未经处理的日志。

## 许可证

Copyright © 2026 ahpls0203-lgtm。本仓库自有代码仅按 [GNU GPL 第 3 版](LICENSE) 授权（SPDX-License-Identifier: `GPL-3.0-only`），不含后续版本。软件按现状提供，不附带担保。第三方依赖及商标的权利归各自权利人。
