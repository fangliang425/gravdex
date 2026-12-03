---
name: codex-orchestration
description: Playbook for Antigravity Orchestrator (Planner & Executor) to autonomously delegate coding, refactoring, testing, and second-opinion review tasks to local Codex via CodexMCP v3.0 with zero-polling waiting, workspace policy compliance, sequential safety, and explicit model visibility.
---

# codex-orchestration: Orchestrator 自主分派 Codex 执行规范 (v3.0)

本规范用于指导 Antigravity 的 Planner 与 Executor 如何在不打扰用户的前提下，把合适的研发子任务自主分派给本机 Codex（`antigravity-codex-mcp` v3.0），并保证**零轮询等待**、**当前工作区串行安全**、**工作区硬策略遵守**与**每次调用的模型透明可见**。

> 若当前项目根目录存在 `GEMINI.md` 或 `.codex-mcp-policy.json`，以项目级约定（如固定 `thread_id`、默认模型/思考强度、职责边界）为最高优先级。

---

## 1. 选定本机 Codex 模型、思考强度与速度档位

首次派发或不确定可用模型时，先调用 `codex_list_models` 获取本机最新可用模型列表与默认配置（或遵守项目 `.codex-mcp-policy.json` / `GEMINI.md`）：

- **常规编码 / 单测 / 中等重构**：使用本机默认主力模型（如 `gpt-6.2-astra` 或 `gpt-6.2-sol`）+ `low` / `medium`。
- **复杂架构 / 疑难 Bug / 跨模块重构 / 深度评审**：按需提升 `reasoning_effort`（`high` / `xhigh`）。
- **快速模式（`service_tier`）**：由本机 `~/.codex/config.toml` 的 `service_tier`（如 `"priority"` / `"ultrafast"`）统一控制；修改后可调用 `codex_manage_threads(action="reset")` 热重载常驻 `codex app-server`。
- **严禁盲猜不存在的模型 ID**：必须使用 `codex_list_models` 返回列表中的 `id`（或省略以使用 `configured_default_model` / 工作区策略默认值）。

---

## 2. 工具矩阵与 Planner 规划契约

当 Planner 判断某步骤适合交给 Codex 时，应在执行计划中明确：
- **调用工具选择**：
  - `codex_ask`：常规只读分析、二审、疑难排障（默认空闲超时 `600s`）。
  - `codex_run_task`：短平快同步操作（预计 2 分钟内完成的小步读写或核对，默认空闲超时 `900s`）。
  - `codex_start_task`：常规编码、重构、全量测试构建、Git/PR/部署或深度思考长任务（支持 `workspace-write` / `read-only`，默认空闲超时 `1800s`，按活跃事件自动续期），返回 `job_id`、零轮询 `wait_command`、独立控制台 `live_url` 与自刷新内联状态卡片。
  - `codex_wait_task` / `codex_list_jobs` / `codex_cancel_task`：查看/等待/取消持久化异步任务。
  - `codex_open_live_app` / `codex_open_status` / `codex_open_monitor`：打开独立 SSE 实时控制台（`http://127.0.0.1:18923`）、右侧执行条或全局统计面板。
- **允许改动的目录/文件范围与禁止越界项**。
- **Codex 完成后 Executor 要执行的独立验收清单**（源码审查、`changed_files` / `diff_stat` 核对、单测/构建、前端变更时的桌面与窄屏浏览器验收）。

---

## 3. 编写高质量 Task Brief（不要倾倒对话全文）

Codex 可以直接读取 `cwd` 下的代码文件，因此 `prompt` 应简洁结构化、无歧义：
- **目标与上下文**：要实现或修复什么业务行为、边界条件是什么。
- **范围与禁区**：明确涉及的文件/模块路径，以及禁止修改的接口、数据契约或安全红线。
- **详细规格**：关键数据结构、状态流转、错误处理；涉及前端 UI 时给出完整布局、视觉规范与多状态交互定义。
- **验收与自测**：交付前必须跑通的测试、构建与静态检查命令。

---

## 4. 零轮询阻塞等待与串行安全闭环（v3.0 核心）

1. **零轮询异步等待（强制）**：
   - 调用 `codex_start_task` 拿到 `job_id` 和 `wait_command`（`python .../run_server.py --wait <job_id>`）后：
     1. 紧接着通过 `run_command(CommandLine=wait_command, WaitMsBeforeAsync=500, NotificationTimeoutSeconds=1200)` 在后台挂起零轮询本地文件阻塞器；
     2. 聊天区仅发送 **1 条** 简明启动提示即可结束本轮等待（内联卡片与 `http://127.0.0.1:18923` 控制台会自动实时刷新步骤与粒子球）；
     3. **严禁使用 `schedule` 定时轮询 `codex_task_status`**，杜绝刷屏、额外 token 消耗和空回复退化乱码；
     4. Codex 结束后的 **0.3 秒内**，`--wait` 进程自动退出并单次唤醒主对话，直接返回最终 JSON 结果。
2. **串行写入与锁冲突处理**：
   - 在 `codex_run_task` / `codex_start_task` 对目标 `cwd` 执行 `workspace-write` 期间，Antigravity **不得同时修改同一工作区文件**。
   - 若命中同工作区写锁报错 `already has an active writer` 或 `.codex-mcp-policy.json` 固定会话拒绝，**严禁私自另开新 `thread_id` 绕过**，应先查看 `codex_list_jobs` / `http://127.0.0.1:18923` 等待或由用户确认取消占用任务。
3. **结果审计与自主返工闭环**：
   - 核对返回的 `changed_files`、`diff_stat`、关键源码及测试构建输出；前端改动需做浏览器桌面与窄屏视觉核查。
   - 发现任何逻辑漏洞、漏测边界或 UI 瑕疵，整理具体修改清单，通过**同一个 `thread_id`** 发回 Codex 返工，直至完全达标。

---

## 5. 强制模型可见性汇报格式

每次调用 Codex 完成后，工具输出首行会明确给出：
`[Codex Model: <model> | Reasoning: <reasoning_effort> | Tier: <service_tier> | Sandbox: <sandbox> | Thread: <thread_id>]`

过程更新和最终回复用户时，**必须明确标出本次实际使用的 Codex 模型、推理等级、速度档位（如有）与会话 ID**，例如：
- `已委派本机 Codex（gpt-6.2-astra / low / priority，thread：01a1f69f-...）完成修改：...`
- 若同一对话中多次调用了不同 Codex 模型，需分别列出各步骤对应的模型。
