---
name: codex-cross-review
description: Use when finishing a coding turn, before committing, or before merging and you want an independent second-model review of the working-tree diff; also when the user asks to set up or run a Claude-to-Codex (or Claude-to-Claude) cross review, mentions a dedicated reviewer session, code review by Codex, an independent second opinion on a change, 调起Codex审查, or 交叉评审.
---

# Codex Cross-Review (Claude 写码 → Codex 审查)

## Overview / 这是什么

异构双模型交叉评审:**Claude 写代码,一条专用的 Codex 会话审查它的改动**。两个不同模型互查,降低同模型盲区。Codex 不可用时,回退到**另一个 Claude 子代理**当审查者。两个 session 通过 `.claude/` 下两个 md 文件交互:Claude 写**意图**,审查者写**结论**。

Core loop: write intent → run reviewer → read verdict → fix real issues → repeat until converged → summarize. The reviewer is an INDEPENDENT process, not this same Claude grading its own work.

## When to use / 何时用

- 收手前 / 提交前 / 合入前,想要独立的第二意见 (independent second opinion on a diff).
- 用户说"调起 Codex 审查 / 交叉评审 / 让另一个模型看看".
- 改动较大或涉及并发、时序、安全、跨模块约定时。
- **Not for:** 纯聊天轮、无代码改动、或一行琐碎改动 (the guards will no-op anyway).

## Files / 交互文件 (all under `.claude/`, gitignored, local-only)

| File | Writer | 作用 |
|------|--------|------|
| `.claude/codex-intent.md` | Claude (you) | 本次意图:目的 / 涉及文件 / 请重点看什么 |
| `.claude/codex-review.md` | Reviewer | 审查结论(你读它、据此迭代) |
| `.claude/.codex-review-session` | script | 钉死的 Codex 审查会话 id(自举后持久化) |
| `.claude/.codex-last-reviewed.hash` | script | 改动指纹(去重,避免重复审同一改动) |

`scripts/codex-review.ps1` is the portable runner: it bootstraps/resumes the Codex session, collects the diff + safety-filtered untracked files, pipes intent+diff to the reviewer, and writes the verdict. It is machine-independent (no hardcoded session id or codex path).

## Operating procedure (AI — follow exactly each coding turn)

1. **Ensure intent is fresh.** BEFORE invoking the reviewer, (re)write `.claude/codex-intent.md` with THIS turn's change. Template:
   ```markdown
   # 本次改动意图
   - 目的 / Why: <one or two lines>
   - 涉及文件 / Files: <paths>
   - 请重点看 / Focus: <correctness? concurrency? a specific risk?>
   - 不需关注 / Out of scope: <generated files, unrelated noise>
   ```
   意图文件**故意排除在指纹之外**——只改它不会触发重复审查 (intent is excluded from the dedup fingerprint).

2. **Run the reviewer.** Invoke the runner (foreground or background); it self-bootstraps the session on first use. Use **forward slashes** in the JSON `cwd` — a Windows backslash path breaks the JSON:
   ```bash
   echo '{"cwd":"E:/water-sensor-controller","stop_hook_active":false}' | \
     powershell -NoProfile -ExecutionPolicy Bypass -File "E:/water-sensor-controller/.claude/skills/codex-cross-review/scripts/codex-review.ps1"
   ```
   Read the runner's stdout to branch:
   - `OK:` → verdict is in `.claude/codex-review.md`. Go to step 4.
   - `NO_DIFF:` / `DUP:` / `LOCKED:` → nothing to do; stop.
   - `NO_CODEX:` (exit 3) or `BOOTSTRAP_FAIL:` / `FAIL:` (exit 4) → **fall back (step 3)**.

3. **Fallback — Claude reviewer (when Codex is unavailable).** Dispatch an INDEPENDENT subagent via the Agent tool (subagent_type `code-reviewer`, else `general-purpose`). Give it the same brief and require it to WRITE the verdict file, so the loop is identical downstream:
   > 你是独立代码审查者(非作者)。审查 `git diff`(含未跟踪新文件)对照 `.claude/codex-intent.md`。
   > 只读分析,按严重程度排序列出:正确性 bug / 边界条件 / 并发·时序 / 与约定不符 / 安全隐患,
   > 每条给 文件:行号 + 修复建议。把结论写入 `.claude/codex-review.md`(覆盖)。不要修改任何源码。

4. **Read & triage the verdict.** Read `.claude/codex-review.md`. For each finding decide: **fix it**, or **dismiss with a one-line reason** (false positive / out of scope / intended). Do not blindly apply suggestions — verify each against the code first. (See `receiving-code-review` if available.)

5. **Loop.** After fixing, update intent if the focus shifted and re-run from step 2. Each new diff re-triggers a real review; an unchanged diff returns `DUP:` and stops the loop for you.

6. **Converge, then summarize.** When the reviewer reports no blocking issues (or only dismissed-with-reason items), STOP looping and produce a Chinese **change summary** (see below).

```dot
digraph loop {
  rankdir=LR; node [shape=box];
  intent [label="写/更新 intent"];
  run [label="运行审查者\nCodex 或 Claude 回退"];
  triage [label="读结论:逐条\n修复 或 标注驳回"];
  conv [shape=diamond, label="还有阻塞项?\nblocking left?"];
  done [label="汇总改动\n(内容/必要性/影响/验证/残留)"];
  intent -> run -> triage -> conv;
  conv -> intent [label="yes: 改完再审"];
  conv -> done [label="no"];
}
```

## Change summary format / 改动汇总(迭代收敛后产出)

迭代很多轮后,用**简明但清晰**的中文汇总,给人类决策用:

- **改动内容**:做了什么(按文件/模块,1 句话粒度)。
- **必要性**:为什么必须改(根因/触发场景),不是"顺手"。
- **影响范围**:谁会受影响、正常路径是否回归、有无行为变化。
- **验证**:编译结果、关键测试/实测结论(给证据,别只说"应该没问题")。
- **残留风险 / 未做**:已知边界、被驳回的审查意见及原因、留待后续的事。

## First-time bootstrap / 首次接入(他人共享后)

1. 安装并登录 Codex CLI(`codex login`)。脚本会在 `%APPDATA%\npm\...` 等处找原生 `codex.exe`。
2. 首次运行 `scripts/codex-review.ps1` 会**自举**一条审查会话、打上专用身份、把 id 存进 `.claude/.codex-review-session`。也可手动建好会话后把 id 写进该文件,或设 `$env:CODEX_REVIEW_SESSION`。
3. (可选)注册为 Stop hook,实现收手即自动审:在 `.claude/settings.local.json` 加
   ```json
   { "hooks": { "Stop": [ { "hooks": [ { "type": "command",
     "command": "powershell -NoProfile -ExecutionPolicy Bypass -File \"<REPO>/.claude/skills/codex-cross-review/scripts/codex-review.ps1\"",
     "timeout": 600, "async": true } ] } ] } }
   ```
   注意 / Note:Stop hook 是 fire-and-forget——它能跑 Codex 审查,但 `NO_CODEX`/`FAIL` 时**不会自动回退到 Claude 子代理**(hook 无法派子代理)。**回退只在技能驱动的手动循环(上面步骤 2–3)里生效**;想要回退能力就走技能循环,而非只挂 hook。
4. 把 `.claude/codex-*.md`、`.claude/.codex-*` 加进 `.gitignore`(本地个人工具,不入库)。

## Windows gotchas / 关键坑(已踩过,勿重推)

1. **必须直接调原生 `codex.exe`**。PATH 上的 `codex` 多是 `.ps1`/`.cmd` 包装,**不转发本进程 stdin** → `codex exec ... -`(从 stdin 读 prompt)**永久卡死**。脚本已自动解析原生 exe;解析不到则退出码 3,改走 Claude 回退。
2. **脚本与本文件改完要存为 UTF-8 带 BOM**:PS 5.1 读无 BOM 的 .ps1 当 GBK → 中文乱码 + here-string 解析错。
3. **`$ErrorActionPreference` 用 `Continue`**:否则 git 的 LF/CRLF 无害 stderr 被当终止错误。
4. **只读沙箱**(`sandbox_mode=read-only` + `approval_policy=never`):审查只需读;模型若试图执行命令被非致命拦下,审查仍基于已嵌入的全部改动完成。

## Common mistakes / 常见错误

- ❌ 让"同一个 Claude"自审自改当作交叉评审 → 失去异构价值。审查者必须是独立进程(Codex 或独立子代理)。
- ❌ 忘了先写 intent 就调审查 → Codex 缺目的,只能瞎猜风险点。intent 是每轮最后一步。
- ❌ 无脑照单全收审查意见 → 先逐条核对代码,假阳性要驳回并记一句理由。
- ❌ 用 `codex exec resume --last` → 会串到别的会话;必须 resume 钉死的审查会话 id。
- ❌ 一直循环不收尾 → 无阻塞项就停,产出中文汇总,别为了"再审一轮"空耗。
