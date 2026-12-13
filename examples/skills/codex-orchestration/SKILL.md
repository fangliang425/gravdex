---
name: codex-orchestration
description: Playbook for Antigravity Orchestrator (Planner & Executor) to autonomously delegate coding, refactoring, testing, and second-opinion review tasks to local Codex via Gravdex with zero-polling kqueue waiting, 1-to-1 project wiring compliance, sequential safety, and explicit model visibility.
---

# codex-orchestration: Orchestrator 自主分派 Codex 执行规范 (Gravdex)

本规范用于指导 Antigravity 的 Planner 与 Executor 在不打扰用户的前提下，通过原生 macOS **Gravdex**（`http://127.0.0.1:18923/mcp`）把合适的研发子任务自主分派给本机官方 Codex，并保证**零轮询内核级唤醒**、**同项目 1 对 1 连线与默认拒绝护栏**、**当前工作区串行安全**以及**每次调用的模型透明可见**。

> 仅使用 Gravdex 为当前 Antigravity 会话注入的最新连线和规则。缺少会话 ID、身份冲突或遭拒时停止调用。不得从共享目录猜测或借用其他会话身份。

---

## 1. 模型、思考强度与速度档位

- 已在 **Gravdex → 连线协作** 建立连线的会话，其 `model`、`reasoning_effort` 与 `service_tier` 由对应连线实时管理，Hook 与引擎会自动注入并热生效，无需手动硬编码 `thread_id`。
- 在当前连线查看可用模型时，可调用 `codex_list_models` 获取本机官方 Codex 支持的模型、推理等级与速度档位（`default` / `priority` / `ultrafast`）。
- **严禁盲猜不存在的模型 ID**：始终使用连线配置或 `codex_list_models` 返回列表中的合法 `id`。

---

## 2. 工具矩阵与 Planner 规划契约

当 Planner 判断某步骤适合交给 Codex 时，应在执行计划中明确：
- **调用工具选择**：
  - `codex_ask`：常规只读分析、二审、疑难排障（默认空闲超时 `1800s`，按本轮事件续期）。
  - `codex_run_task`：短平快同步操作（预计 2 分钟内完成的小步读写或核对，默认空闲超时 `1800s`，按本轮事件续期）。
  - `codex_start_task`：常规编码、重构、全量测试构建、Git/PR 或深度思考长任务（支持 `workspace-write` / `read-only`，默认空闲超时 `1800s`，按活跃事件自动续期），返回 `job_id` 与零轮询原生 `wait_command`。
  - `codex_wait_task` / `codex_list_jobs` / `codex_cancel_task`：查看、等待或取消持久化异步任务。
  - `codex_manage_threads` / `codex_open_live_app` / `codex_open_monitor` / `codex_open_status`：查看本连线的常驻线程、唤起 Gravdex 窗口或查看运行状态与额度。
- **允许改动的目录/文件范围与禁止越界项**。
- **Codex 完成后 Executor 要执行的独立验收清单**（源码审查、`changed_files` / `diff_stat` 核对、单测/构建验证）。

---

## 3. 编写高质量 Task Brief（不要倾倒对话全文）

Codex 可以直接读取 `cwd` 下的代码文件，因此 `prompt` 应简洁结构化、无歧义：
- **目标与上下文**：要实现或修复什么业务行为、边界条件是什么。
- **范围与禁区**：明确涉及的文件/模块路径，以及禁止修改的接口、数据契约或安全红线。
- **详细规格**：关键数据结构、状态流转、错误处理；涉及 UI 时给出布局、视觉与交互约束。
- **验收与自测**：交付前必须跑通的测试、构建与静态检查命令。

---

## 4. 零轮询阻塞等待与串行安全闭环

1. **零轮询异步等待（强制）**：
   - 收到发送回执后，立即用回执里的 `job_id` 调用 `codex_wait_task` 获取最终原文。等待超时只续等同一编号，不重复发送。
   - 用 `codex_wait_task` 接收本连线的后台任务结果。若需要转入后台等待，原样运行 `codex_start_task` 返回的 `wait_command`，完成后调用一次 `codex_task_status` 展示回复卡片。禁止用 `schedule` 轮询。
2. **默认拒绝与串行写入安全**：
   - 在 `codex_run_task` / `codex_start_task` 对目标 `cwd` 执行 `workspace-write` 期间，Antigravity **不得同时修改同一工作区文件**。
   - 若命中未连线默认拒绝、跨项目拦截或同工作区写锁报错（`already has an active writer`），**严禁私自另开新 `thread_id` 绕过**，应停止调用 Codex，改由 Antigravity 处理或提示用户在 Gravdex 建立/确认连线。
3. **结果审计与自主返工闭环**：
   - 核对返回的 `changed_files`、`diff_stat`、关键源码及测试构建输出。
   - 发现任何逻辑漏洞或漏测边界，整理具体修改清单，继续通过同一连线发回 Codex 返工，直至完全达标。

---

## 5. 强制模型可见性汇报格式

每次调用 Codex 完成后，工具输出首行会明确给出：
`[Codex Model: <model> | Reasoning: <reasoning_effort> | Tier: <service_tier> | effective_sandbox: <sandbox> | Thread: <thread_id>]`

过程更新和最终回复用户时，**必须明确标出本次实际使用的 Codex 模型、推理等级、速度档位（如有）与会话 ID**，例如：
- `已委派本机 Codex（gpt-6.2-sol / high / priority，thread：019d...）完成修改：...`
- 若同一对话中多次调用了不同 Codex 模型，需分别列出各步骤对应的模型。
