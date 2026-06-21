# codex-cross-review (shareable skill)

异构双模型交叉评审技能:**Claude 写代码 → 专用 Codex 会话(或回退的独立 Claude 子代理)审查**,
两 session 经 `.claude/` 下 md 文件交互,内置「迭代到收敛 + 中文改动汇总」。

## 文件 / Files
- `SKILL.md` — 技能本体(双语:中文给人,英文给 AI 执行)。
- `scripts/codex-review.ps1` — 可移植运行器(自举/续接 Codex 会话、采集 diff、调审查、写结论)。机器无关。
- `README.md` — 本说明。

## 共享给他人 / Sharing
拷贝整个 `codex-cross-review/` 目录到对方项目的 `.claude/skills/` 下即可。对方首次用时:
1. 装并登录 Codex CLI(`codex login`);没有 Codex 也能用——会回退到独立 Claude 子代理评审。
2. 首次运行脚本会自举一条专用审查会话,id 存进 `.claude/.codex-review-session`。
3. 详见 `SKILL.md` 的 "First-time bootstrap / 首次接入" 与 "Windows gotchas"。

## 注意 / Notes
- `.ps1` / `SKILL.md` 必须存为 **UTF-8 带 BOM**(否则 PS 5.1 当 GBK,中文乱码)。
- 把 `.claude/codex-*.md` 与 `.claude/.codex-*` 加入 `.gitignore`(本地个人工具,不入库)。
- 当前为 Windows / PowerShell 实现;移植到 *nix 需把运行器改写为 bash(逻辑同:guards → 采集 → 喂 stdin → 写结论)。
