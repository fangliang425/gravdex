<div align="center">

<img src="./macos/assets/AppIcon-1024.png" width="112" height="112" alt="Gravdex App Icon" />

# Gravdex

**纯 Swift 原生 macOS 桌面控制台与 MCP 桥接器——让 Google Antigravity 无缝编排并可视化协作调度本机官方 OpenAI Codex。**

[English](./README.md) · **简体中文**

[![CI](https://github.com/fangliang425/gravdex/actions/workflows/ci.yml/badge.svg)](https://github.com/fangliang425/gravdex/actions/workflows/ci.yml)
[![Platform](https://img.shields.io/badge/macOS-13%2B%20Native-111827?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-Pure%20Native%20(Zero%20Deps)-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org/)
[![Protocol](https://img.shields.io/badge/Protocol-Official%20codex%20app--server-10b981?style=flat-square)](https://openai.com/codex/)
[![License: MIT](https://img.shields.io/badge/License-MIT-3b82f6?style=flat-square)](./LICENSE)

</div>

> [!IMPORTANT]
> **特别致谢原作者**
>
> 本项目脱胎并深受 [**@poliucode**](https://github.com/poliucode) 开源的 [**`poliucode/antigravity-codex-mcp`**](https://github.com/poliucode/antigravity-codex-mcp) 启发。
> 基于 OpenAI 官方 `codex app-server --stdio` 协议直连、Frosted Graphite 视觉设计语言、7 态变形粒子球以及官方 5 小时 / 周额度实时监控，均源于原作者的精彩构想。在此向原作者致以诚挚的感谢！
>
> 如果你在 **Windows / Linux** 上需要跨平台 Python 版本，推荐直接使用上游原项目 [`poliucode/antigravity-codex-mcp`](https://github.com/poliucode/antigravity-codex-mcp)；同时也非常鼓励你 Fork 本仓库，将其架构改造并移植到你自己的平台与工作流中。

<div align="center">
  <img src="./docs/images/zh/overview-dark.png" alt="Gravdex 概览视图（深色主题）" width="96%" />
</div>

<details>
<summary>展开预览浅色主题（Frosted Graphite Light）</summary>
<br />
<div align="center">
  <img src="./docs/images/zh/overview-light.png" alt="Gravdex 概览视图（浅色主题）" width="96%" />
</div>
</details>

---

## 核心特性

- **原生 Swift 应用**。`Gravdex.app` 包含常驻的 SwiftUI、Metal、MCP 服务和轻量的 `GravdexHook`，无需额外的 Python、Node 或 Electron 运行环境。
- **可视化 1 对 1 同项目连线与默认拒绝护栏** — 左侧直接只读扫描本机 Antigravity SQLite（WAL 安全）项目会话，右侧拉取官方 Codex `thread/list` 线程。选好两端后，确认协作方式即可连线。跨进程 `flock` 强保证双向 1 对 1 唯一性，未连线或跨项目的会话默认拒绝（Fail-Closed）调用 Codex。
- **项目级 `GEMINI.md` 幂等自动同步** — 建立连线后自动在目标项目维护 `<!-- GRAVDEX:AUTO-WIRE:START -->` 标记块（100% 保留手写规则，自动将未跟踪的 `GEMINI.md` 写入 `.git/info/exclude`，兼容普通仓库与 Git worktree），断开最后一条连线时自动干净清理。
- **单连线热切换模型、思考强度与速度档位** — 动态读取官方 Codex `model/list`（`serviceTiers` + `supportedReasoningEfforts`），每条连线独立选择模型、思考强度（`low`–`ultra`）与速度档位（`标准` / `Fast` / `Ultrafast`），无需重启 `codex app-server` 即刻生效。
- **免轮询等待**。`codex_wait_task` 直接返回结果。需要后台等待时，原样执行 `codex_start_task` 返回的 `wait_command`，通过 macOS `kqueue` 等待本连线的任务文件。
- **实时中英文双语切换（`EN / 中文`）** — 首次启动自动跟随 macOS 系统语言，支持在主窗口顶栏、菜单栏弹窗或应用菜单一键实时切换简体中文 / English，同步刷新全部标签页、配额文案、菜单栏、退出弹窗与系统通知，无需重启。
- **纯官方协议直连 · 本地安全加固** — 100% 通过本机官方 `codex app-server --stdio` 通信，零逆向、零 Cookie 抓取、零第三方反代；HTTP 服务端仅监听 `127.0.0.1`，内置 `Host` / `Origin` DNS 重绑定防护与敏感密钥自动脱敏。

---

## 界面预览

### 连线协作画布与双向对话信道
左侧选 Antigravity 会话，右侧选同项目的 Codex 线程。工作时，光点沿连线移动。对话可停靠在主窗口右侧，切换栏目时仍能查看。

<div align="center">
  <img src="./docs/images/zh/wiring-dark.png" alt="Gravdex 连线协作画布" width="96%" />
</div>

### 原生 macOS 菜单栏弹窗（深色 / 浅色）
关闭主窗口后，Gravdex 退到菜单栏，MCP 服务继续运行。按 `⌘Q` 退出时会弹出确认框。有 Codex 任务运行时会显示高风险提醒。重启 Codex 期间，`⌘Q` 会显示进度，请等重启结束再退出 Gravdex。

<div align="center">
  <img src="./docs/images/zh/menubar-popover.png" alt="Gravdex 菜单栏弹窗（深浅双主题）" width="78%" />
</div>

<details>
<summary>展开查看更多视图：任务与 Diff 审计 · 宿主进程与实时日志</summary>
<br />
<div align="center">
  <img src="./docs/images/zh/jobs-dark.png" alt="Gravdex 任务与历史 Diff 视图" width="96%" />
  <br /><br />
  <img src="./docs/images/zh/runtime-dark.png" alt="Gravdex 宿主与进程遥测视图" width="96%" />
</div>
</details>

---

## 实测性能数据

以下数据在 Apple Silicon macOS 上实测验证（可通过 `make test` 直接复现基准测试）：

| 子系统 / 指标 | 优化前 / 冷路径基准 | Gravdex（v4.2 纯 Swift） | 提升幅度 |
| :--- | :--- | :--- | :--- |
| **静置空载 CPU 占用** | `23.3%`（常驻动画 + 轮询） | **`0.0%`**（5 秒静置消耗 `0.00s` CPU） | 零后台能耗 |
| **常驻内存占用（RSS）** | Python + WebView 组合栈 | **`~42.6 MB`**（单进程原生二进制） | 极致轻量 |
| **遥测日志热读（`LineCache`）** | `108.2 ms`（冷扫描全量 JSONL） | **`3.85 µs`**（inode + 增量尾部缓存） | **~28,000× 加速** |
| **进程内存采样** | `1.92 ms`（拉起 `/bin/ps`） | **`0.61 µs`**（`proc_pidinfo` 系统调用） | **~3,199× 加速** |
| **零分配 ISO-8601 解析** | `449 µs`（`ISO8601DateFormatter`） | **`0.21–0.24 µs`**（纯 UTF-8 字节解析） | **~2,000× 加速** |
| **Antigravity 会话目录（100 行）** | `6.33 ms`（冷读 SQLite + 标注） | **`26.5–31.8 µs`**（`kqueue` + WAL 指纹） | **~214–239× 加速** |
| **模型目录读取（24 模型）** | `396–447 µs`（磁盘 JSON 解码） | **`2.5–3.1 µs`**（时间戳内存缓存） | **~141–159× 加速** |
| **本地 HTTP `/api/runtime`** | `10.10 ms` | **`0.15–0.24 ms`**（HTTP/1.1 Keep-Alive） | **~42–68× 加速** |
| **异步任务唤醒（`--wait`）** | `250 ms`（4 Hz `usleep` 轮询） | **`0.11 ms`** 内核唤醒 / **`1.7 ms`** CLI 输出 | 内核 `EVFILT_VNODE` |
| **CLI Hook 响应（`--hook-no-poll`）** | 中位 `16.52 ms`（峰值 `72.7 ms`） | 中位 **`7.92 ms`**（峰值 `9.06 ms`） | 10 ms 内无感护栏 |

---

## 系统架构

```mermaid
flowchart LR
    subgraph AGY["Google Antigravity"]
        ORCH["Planner / Executor<br/>读取 GEMINI.md 与 Rule"]
        HOOK["生命周期 Hook<br/>--hook-sync · --hook-no-poll"]
        WAIT["后台等待器<br/>wait_command"]
    end

    subgraph GRAVDEX["Gravdex.app（原生 Swift 服务和 Hook）"]
        UI["SwiftUI + Metal 桌面控制台<br/>菜单栏 · 4 标签页 · 3D 粒子球"]
        MCP["内置 MCP Streamable HTTP<br/>127.0.0.1:18923/mcp"]
        CORE["GravdexCore 引擎<br/>SQLite WAL · kqueue · flock · GitAudit"]
    end

    CODEX["本机 OpenAI 官方 Codex<br/>codex app-server --stdio<br/>（官方进程直连，零中转代理）"]

    ORCH <-->|"MCP stdio"| CARDS["Gravdex --mcp-stdio --inline-cards"]
    CARDS <-->|"Unix socket"| CORE
    HOOK -->|"PreToolUse 自动连线 / 默认拒绝"| CORE
    WAIT -.->|"kqueue EVFILT_VNODE (&lt;2ms)"| CORE
    UI <--> CORE
    MCP <--> CORE
    CORE <-->|"官方本地 JSON-RPC"| CODEX
```

---

## 官方协议直连与安全说明

> [!NOTE]
> **100% 基于 OpenAI 官方协议运行——零逆向、零抓包、零第三方中转、无非官方接入风控风险。**

- **直连本机官方二进制**：直接拉起你本机安装的 OpenAI 官方 `codex` 执行 `codex app-server --stdio`，与官方 IDE 插件和 Codex 桌面端使用完全一致的本地 JSON-RPC 接口。
- **零凭证接触**：代码不读取、不解析、不上传 `~/.codex` 中的任何 Cookie 或登录态，鉴权完全交由官方客户端自行维护（如需按量 API Key 计费，可显式设置 `CODEX_ALLOW_API_KEY=1`）。
- **本地网络与文件安全加固**：严格绑定 `127.0.0.1`，对 `Host` / `Origin` 实施 Fail-Closed DNS 重绑定校验（拒绝 `null` 及跨源请求返回 `403`），校验 `job_id` 防止路径穿越，使用 POSIX `flock` 保证多进程写安全，并自动脱敏日志中的 Bearer Token、JWT、API Key 等敏感凭据。

### 连线后，谁能用 Codex 会话

确认连线时，Gravdex 先通过 `thread/resume` 打开选中的 Codex 会话，接管成功后才保存连线。此时使用同一本机数据目录的其他 Codex 客户端不能再向这条会话输入。

- **其他应用占用中**。默认选择「等待接管」。Gravdex 会在后台重试，释放后自动连线。其他连线可以继续使用。你可以定位会话、立即重试或取消等待。切换窗口未必会释放会话。等待期间不创建连线记录，退出 Gravdex 会取消等待。
- **桌面端一直不释放**。点「重启 Codex…」，核对会话和应用名称（部分版本显示为 ChatGPT）。这会退出整个桌面应用，其他任务可能中断，请先保存工作。点「重启并接管」后，Gravdex 会再次检查。会话已释放就直接连线。仍被占用时，Gravdex 请求桌面端正常退出，优先接管所选会话，无论接管成功与否都会尝试重新打开桌面端。无法确认应用身份或退出超时就停止，不强制结束进程。若占用来自其他客户端，重启桌面端可能无效。
- **退出较慢时**。20 秒后可点「停止等待」，也可以继续处理保存提示。Gravdex 总共最多等 2 分钟。如果停止等待后桌面端才退出，请手动重开。确认退出后，Gravdex 给优先接管留出最多 8 秒，随后尝试重开桌面端，最多等 12 秒确认启动。已经写入的连线不会因为重开失败而撤销。
- **可选命令**。只有 Gravdex 正显示外部占用提示时，`Gravdex --restart-codex` 才能打开同一个确认框。返回 0 只表示确认框已打开。全程可以直接点按钮，无需使用终端。
- **旧连线已断开，上一轮任务仍在运行**。如果 Gravdex 能核对原连线、会话 ID 和当前任务 ID，可选「强制接管」。再次确认后，Gravdex 只请求中断这一轮，等它停止后再接管。已经写入的文件会保留。此操作不会重启桌面端。

暂停协作仍保留占用。断开时，Gravdex 调用 `thread/unsubscribe` 释放会话。有任务在执行时，默认等它结束再释放。完全退出或崩溃会释放占用。重启时，Gravdex 会尝试恢复已保存的连线，尚未恢复的连线会显示「等待接管」。

菜单栏和对话栏显示已用时间。提问、同步执行和后台任务默认在连续 1,800 秒没有收到本轮事件后请求中断。`timeout_sec` 可设为 10 到 7,200 秒。客户端的请求期限另算。耗时长的执行任务可用 `codex_start_task` 和 `--wait`。同一用户、同一连线索引下的 `--mcp-stdio` 优先使用已运行的桌面服务。

### 连线记录存在哪里

每次连接都在双方共同的项目根目录创建 `gravdex/<连线编号>/`。其中 `binding.json` 保存连线配置，`messages.jsonl` 保存双方经 Gravdex 交换的消息，`jobs/` 保存任务及同步调用的状态和结果，`telemetry.jsonl` 保存统计明细。对话面板显示当前连线最近 1,000 条消息。目录自带 Git 忽略规则。如果项目文件夹通过云盘共享，记录也可能被同步。

暂停会保留记录。点击断开后，弹窗会显示将删除的目录。取消会保留连线和数据。确认后永久删除整个编号目录，包括手动放进去的文件。正在执行的任务不会自动停止。重连会生成新编号。Codex 和 Antigravity 的原始会话不受影响。

本机 `~/.gemini/config/` 保存路由索引、会话列表缓存、全局偏好、Hook 签名密钥以及用于避免重复注入的摘要。路由索引只记录连线、项目、端点、启用状态和校验值。每条连线的 `rules.md` 是规则的可读副本。请在 Gravdex 编辑，服务按校验通过的 `binding.json` 执行。

---

## 快速开始

### 1. 环境要求
- **macOS 13.0+**（Ventura / Sonoma / Sequoia，支持 Apple Silicon 与 Intel）
- **Xcode Command Line Tools**（未安装可执行 `xcode-select --install`）
- 本机已安装并登录 **OpenAI 官方 Codex**（确认 `codex login` 或 Codex 桌面端处于登录状态）

### 2. 克隆、编译与安装

```bash
git clone https://github.com/fangliang425/gravdex.git
cd gravdex

# 编译 Gravdex.app 并原子化安装到 /Applications/Gravdex.app
make install

# 启动 Gravdex（启动即监听 http://127.0.0.1:18923/mcp）
open /Applications/Gravdex.app
```

> `make install` 会构建自签名的独立 `/Applications/Gravdex.app`，并通过 APFS 原子交换（`renameatx_np` + `RENAME_SWAP`）完成零中断更新，签名校验失败时自动回滚。

### 3. 在 Antigravity 中注册 MCP 服务

在 `~/.gemini/config/mcp_config.json` 中添加 `"codex"` 服务（完整配置模板见 [examples/mcp_config.json](./examples/mcp_config.json)）：

```json
{
  "mcpServers": {
    "codex": {
      "command": "/Applications/Gravdex.app/Contents/MacOS/Gravdex",
      "args": ["--mcp-stdio", "--inline-cards"],
      "timeoutSeconds": 1800,
      "enabled": true,
      "tools": {
        "codex_ask": { "eager": true },
        "codex_wait_task": { "eager": true }
      }
    }
  }
}
```

升级时只调整 `codex` 服务，删除它的 `serverUrl`，合并已有工具设置并保留原来的审批权限。普通 HTTP 和不带 `--inline-cards` 的 stdio 保留同步返回方式。

### 4. 配置必需的生命周期 Hook 和可选的编排规则

将仓库内置的模板复制或合并到 `~/.gemini/config/`：

- **生命周期与禁轮询 Hook**：[examples/hooks.json](./examples/hooks.json) → `~/.gemini/config/hooks.json`
- **Orchestrator 路由规则**：[examples/rules/codex-orchestrator.md](./examples/rules/codex-orchestrator.md) → `~/.gemini/config/rules/codex-orchestrator.md`
- **派发与验收 Skill**：[examples/skills/codex-orchestration/SKILL.md](./examples/skills/codex-orchestration/SKILL.md) → `~/.gemini/config/skills/codex-orchestration/SKILL.md`
- **可选仓库级硬策略**：[examples/codex-mcp-policy.example.json](./examples/codex-mcp-policy.example.json) → `<你的项目>/.codex-mcp-policy.json`

### 5. 环境自检与连线

```bash
/Applications/Gravdex.app/Contents/MacOS/Gravdex --doctor
```

在 **连线协作** 中选好同项目的两端，勾选一种或两种协作方式。每项旁边的「编辑」可修改本条连线的规则，也可恢复默认。确认前不会写入连线或项目文件。

- **分工执行**（默认）由 Antigravity 拆解任务、设计方案并独立验收，Codex 完成已授权的实施和测试。
- **对抗式讨论**仅在问题复杂或用户明确要求时使用 `codex_ask`。双方针对关键假设交换反例和证据，不限回合。遇到僵局时确定验证条件或询问缺失的决策。单选时禁止派工，直发也只读。
- **双选**时，必要的讨论先达成共识，再按用户授权派工。用户只要求讨论时，交付方案即止。

在画布底部或对话顶部编辑规则。每个项目的 `GEMINI.md` 只保留一个公共说明区块，不列出连线、会话 ID 或各自的规则。保留用户手写内容。自动标记损坏时暂停调用，修复后点击画布底部的 GEMINI.md 按钮。

用 [hooks.json](./examples/hooks.json) 配置 `SessionStart`、`PreInvocation` 和 `PreToolUse`。每次模型调用前，按 Antigravity 提供的 `conversationId` 和项目匹配连线，只注入本会话的新规则。工具调用前检查规则版本并签名，MCP 再核对签名、工具参数、双方 ID 和任务归属。缺少 ID、身份冲突、暂停或中途换线时拒绝调用。HTTP 和 stdio 共用这些检查。旧的无身份等待命令和全局消息记录不再使用。

### 在 Antigravity 聊天页看双方原文

支持 [MCP Apps](https://antigravity.google/docs/mcp-apps/) 的 Antigravity 桌面端在发出问题时显示紫色提问卡。收到回复后，最终结果一起显示提问和绿色的 Codex 原文卡。即使 Antigravity 把先前的操作折叠到「Worked for」，仍能看到这一轮问答。长文可在卡片内滚动。

`codex_ask` 和 `codex_run_task` 每次只向 Codex 发一次请求。Antigravity 拿到发送回执后，自动用同一个 `job_id` 调用 `codex_wait_task`。只有同一条有效连线能取回原文。若等待超时，继续等待同一编号。不要重新发送。`codex_start_task` 保留后台任务编号和等待命令。额外的 `gravdex_receipt_view` 仅供卡片判断是否收起临时提问，只返回布尔值，不能读取对话。

回执由当前 MCP 进程保管。请在所有回复收完后再刷新工具。若中途重启或停止等待，先在 Gravdex 查看该连线的任务和记录。旧消息不会自动补卡。CLI 和 IDE 仍可读取文本结果。

**升级后怎样刷新工具**

1. 确认新版 Gravdex 已在运行，等所有连线的 Codex 调用结束。
2. 在 Antigravity 打开 **Plugins → Installed → MCP Servers**，点击 **codex** 这一行的 **⋮ → Restart**。这会让 Antigravity 重新读取工具定义。保留原有连线，无需退出 Codex。
3. 查看下一次调用。卡片应直接出现在对话中，无需展开 `Worked for`。刷新前的历史记录仍按原样显示。

Gravdex 无法代替 Codex 在空闲的 Antigravity 会话中主动发言。断开会删除 Gravdex 连线目录，已写进客户端会话的历史仍由客户端管理。共享项目内具有本机文件读取权限的进程可以读取文件，连线校验只约束 Gravdex 的路由和工具。

点击右上角「对话」或按 ⇧⌘D 展开或收起右栏。上翻时不会因收到回复而跳走，点「回到最新」恢复跟随。

---

## CLI 子命令与 MCP 工具

### 原生 CLI 子命令（`Gravdex`）

| 命令 | 说明 |
| :--- | :--- |
| `Gravdex`（无参数） | 启动桌面控制台 + 顶部菜单栏 + 内置 MCP HTTP 服务端（单实例防重） |
| `Gravdex --wait <job_id> --conversation-id ID --binding-id ID [--timeout SEC]` | 等待当前连线的任务，完成后输出 JSON |
| `GravdexHook` 和 `Gravdex --hook-sync` | 前者处理每轮规则和调用校验，后者在会话启动时同步列表 |
| `Gravdex --hook-no-poll` | Antigravity `PreToolUse` 护栏，物理拦截针对 Codex 任务的 `schedule` 轮询 |
| `Gravdex --doctor` | 检查本机 Codex 二进制、认证模式、配置目录与常驻服务健康状态 |
| `Gravdex --mcp-stdio --inline-cards` | Antigravity 双卡片模式 |
| `Gravdex --mcp-stdio` | 可选的 MCP JSON-RPC 2.0 Stdio 模式 |
| `Gravdex --version` / `--help` | 输出当前版本号或命令行帮助 |

<details>
<summary>展开查看 MCP 工具一览（<code>/mcp</code> 共暴露 12 个工具）</summary>
<br />

| 工具名 | 说明 |
| :--- | :--- |
| `codex_list_models` | 列出本机官方 Codex 可用模型、推理等级与速度档位 |
| `codex_ask` | 只读技术咨询、架构二审、根因分析与代码评审 |
| `codex_run_task` | 在指定 `cwd` 同步执行编码/评审任务，返回 `changed_files` 与 `diff_stat` |
| `codex_start_task` | 后台启动任务，返回 `job_id` 和 `wait_command` |
| `codex_task_status` | 查询异步任务的实时阶段、步骤、耗时与最终结果 |
| `codex_wait_task` | 进程内阻塞等待异步任务完成（零轮询） |
| `codex_list_jobs` | 列出运行中及近期持久化的 Codex 任务 |
| `codex_cancel_task` | 中断运行中的异步任务并释放工作区写锁 |
| `codex_manage_threads` | 仅列出当前连线的常驻线程。断开和释放在 Gravdex 中处理 |
| `codex_open_live_app` | 将 Gravdex 原生窗口前置显示并返回运行状态 |
| `codex_open_monitor` | 返回遥测统计、近 7 天趋势、模型分布与官方额度缓存 |
| `codex_open_status` | 返回当前 Codex 引擎状态、工作区写锁、在途任务与活跃连线 |

</details>

---

## 环境变量与构建配置

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `CODEX_LIVE_PORT` | `18923` | 内置 MCP Streamable HTTP 服务端口（`1024`–`65535`） |
| `CODEX_BIN` | 自动探测 | 显式指定本机官方 `codex` 可执行文件路径 |
| `CODEX_ALLOW_API_KEY` | 未开启 | 设为 `1` / `true` 时使用官方 `OPENAI_API_KEY` / `CODEX_API_KEY` 按量计费 |
| `GRAVDEX_CONFIG_DIR` | `~/.gemini/config` | 全局索引、缓存和运行状态目录 |
| `CODEX_JOBS_DIR` | `~/.gemini/config/codex-jobs` | 独立任务的记录目录 |
| `CODEX_TELEMETRY_FILE` | `~/.gemini/config/codex-mcp-telemetry.jsonl` | 独立任务的统计文件 |
| `BUNDLE_ID`（构建时） | `com.fangliang.gravdex` | 执行 `swift/build_gravdex.sh` 时自定义 macOS Bundle ID |
| `INSTALL_DEST`（构建时） | `/Applications/Gravdex.app` | 执行 `swift/build_gravdex.sh --install` 时自定义安装路径 |

---

## 开源共建、魔改与跨平台移植

> [!TIP]
> **非常欢迎拿去魔改、二次开发与跨平台移植！**

Gravdex 最初是围绕作者个人的 macOS + Google Antigravity + OpenAI Codex 日常研发工作流打造的工具。由于不同用户的系统版本、工具链和目录习惯各有差异，**项目中难免还存在一些边界 Bug 或不够完善之处**，欢迎直接动手修复、提 Issue 或提交 PR。

我们也非常鼓励社区基于本项目进行自由改造：
- **移植到 Windows / Linux**：可沿用这套设计思路——本地 Streamable HTTP MCP 服务 + 严格 1 对 1 项目连线 + 基于 `inotify` / `ReadDirectoryChangesW` 的零轮询 `--wait` + 自动同步项目规则文件。
- **适配其他 AI 编程 Agent**：只需替换 `AgyCatalog.swift`（会话发现）与 `GeminiSync.swift`（规则同步），即可轻松将 Codex（或其他 CLI Agent）接入 Claude Code、Cursor、Windsurf 或你自己的编排平台。
- **扩展更多语言**：已内置 `EN / 中文` 实时双语切换（`L10n.swift`），欢迎社区在此基础上扩展更多语言本地化。

### 本地开发与测试

```bash
# 运行全部 32 项 Swift Testing 自动化测试（6 个测试套件）
make test

# 仅本地编译 Gravdex.app（不安装到 /Applications）
make build

# 重新生成 1024x1024 原生应用图标
make icon

# 清理本地构建产物
make clean
```

完整版本演进记录请参见 [CHANGELOG.md](./CHANGELOG.md)。

---

## 开源协议

本项目采用 [MIT License](./LICENSE) 开源（Copyright (c) 2026 `poliucode`, Copyright (c) 2026 `fangliang425`）。你可以自由使用、修改、Fork、跨平台移植及用于个人或商业项目。
