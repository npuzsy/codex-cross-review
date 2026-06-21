<#
.SYNOPSIS
  可移植的「Claude -> Codex 改动审查」运行器 / Portable Claude->Codex change-review runner.

.DESCRIPTION
  人类向(中文):
    把当前工作区改动(已跟踪 diff + 安全过滤后的未跟踪新文件)连同 .claude/codex-intent.md
    里的「本次意图」打包,喂给一条**专用的 Codex 审查会话**,审查结论写到 .claude/codex-review.md。
    本脚本机器无关:会话 ID 从 .claude/.codex-review-session(或 $env:CODEX_REVIEW_SESSION)读取,
    没有就自举一条并打上「专用审查」身份;找不到 codex 可执行体时以非零码退出,提示上层改用
    Claude 子代理回退评审。可作为 Claude Code 的 Stop hook,也可手动/由技能调起。

  AI-facing (English):
    Bundle the working-tree diff (tracked diff + safety-filtered untracked NEW files) plus the
    intent in .claude/codex-intent.md, pipe it on stdin to a DEDICATED Codex review session, and
    write the verdict to .claude/codex-review.md. Machine-independent: the session id comes from
    .claude/.codex-review-session (or $env:CODEX_REVIEW_SESSION); if absent it bootstraps one and
    brands it as the review session. Exit codes:
      0  review produced (or guard-skipped: no diff / dup / lock held)
      3  Codex executable not found        -> caller should use the Claude-subagent fallback
      4  Codex invocation failed (network/archived session) -> caller may retry or fall back

  Windows gotchas baked in (cost hours, do NOT re-derive):
    1. Call the native codex.exe directly. The `codex` on PATH is often a .ps1/.cmd wrapper that
       does NOT forward this process's stdin -> `codex exec ... -` (read prompt from stdin) HANGS.
    2. Save THIS .ps1 as UTF-8 WITH BOM, or PS 5.1 reads it as GBK -> mojibake + here-string errors.
    3. Use $ErrorActionPreference='Continue', not 'Stop': git writes harmless warnings to stderr.
#>

$ErrorActionPreference = 'Continue'
try {
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding           = [System.Text.Encoding]::UTF8
} catch { }

# ---- Stop-hook JSON on stdin (optional; also works when run manually) ----
# Use IsInputRedirected: reading In on a truly interactive console (no pipe) would block.
$raw = ''
try { if ([Console]::IsInputRedirected) { $raw = [Console]::In.ReadToEnd() } } catch { }
$hook = $null
if (-not [string]::IsNullOrWhiteSpace($raw)) {
    try { $hook = $raw | ConvertFrom-Json -ErrorAction Stop } catch { $hook = $null }
}
if ($hook -and $hook.stop_hook_active) { exit 0 }   # guard 1: re-entrancy

$cwd = if ($hook -and $hook.cwd) { [string]$hook.cwd } else { (Get-Location).Path }
if (-not (Test-Path $cwd)) { exit 0 }
Set-Location -LiteralPath $cwd

function Get-GitText([string[]]$GitArgs) {
    $out = & git -C $cwd -c core.quotepath=false @GitArgs 2>$null
    if ($null -eq $out) { return '' }
    return ($out -join "`n")
}
$null = Get-GitText @('rev-parse', '--is-inside-work-tree')
if ($LASTEXITCODE -ne 0) { exit 0 }

# ---- Ensure the two interaction docs exist under .claude/ (req: auto-create) ----
# intent.md is the INPUT doc (Claude rewrites it each turn); created here only as a stub
# so the contract holds even on a fresh repo. review.md is the OUTPUT, produced by `-o` below.
$claudeDir = Join-Path $cwd '.claude'
if (-not (Test-Path $claudeDir)) { New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null }
$intentDoc = Join-Path $claudeDir 'codex-intent.md'
if (-not (Test-Path $intentDoc)) {
    Set-Content -LiteralPath $intentDoc -Encoding UTF8 -Value "# 本次改动意图 / Intent`n- 目的 / Why:`n- 涉及文件 / Files:`n- 请重点看 / Focus:`n- 不需关注 / Out of scope:`n"
}

# ---- Resolve native codex executable (skip the stdin-eating wrapper) ----
function Resolve-CodexExe {
    $candidates = @(
        (Join-Path $env:APPDATA 'npm\node_modules\@openai\codex\node_modules\@openai\codex-win32-x64\vendor\x86_64-pc-windows-msvc\bin\codex.exe'),
        (Join-Path $env:LOCALAPPDATA 'codex\codex.exe')
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    $cmd = Get-Command codex.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and ($cmd.Source -match '\.exe$')) { return $cmd.Source }
    return $null
}
$CodexExe = Resolve-CodexExe
if ($null -eq $CodexExe) {
    Write-Output "NO_CODEX: 未找到原生 codex.exe -> 上层请改用 Claude 子代理回退评审 (use Claude-subagent fallback)."
    exit 3
}

# ---- Resolve / bootstrap the dedicated review session id ----
$sessionFile = Join-Path $cwd '.claude\.codex-review-session'
$ReviewSessionId = $env:CODEX_REVIEW_SESSION
if ([string]::IsNullOrWhiteSpace($ReviewSessionId) -and (Test-Path $sessionFile)) {
    $ReviewSessionId = (Get-Content -LiteralPath $sessionFile -Raw -ErrorAction SilentlyContinue).Trim()
}
$brand = @'
你是本项目「专用代码审查会话」。Claude Code 写代码,你审查它的改动 —— 这是异构双模型交叉评审。
You are the DEDICATED CODE-REVIEW session for this project. Claude writes code; you review its diffs.
每次我会用 stdin 给你「改动意图 + 完整 diff(含未跟踪新文件)」。请只读分析,按严重程度排序列出:
正确性 bug、边界条件、并发/时序、与既有约定不符、安全隐患;每条给 文件:行号 定位 + 简短修复建议。
You are READ-ONLY: never modify files or run state-changing git commands. Reply "请确认你已就位" if ready.
'@
if ([string]::IsNullOrWhiteSpace($ReviewSessionId)) {
    Write-Output "BOOTSTRAP: 无审查会话,正在自举一条并打上专用审查身份 (creating dedicated review session)..."
    $bootOut = & $CodexExe exec --json --skip-git-repo-check `
        -c sandbox_mode="read-only" -c approval_policy="never" $brand 2>$null
    # session_configured event carries the new session id
    $m = [regex]::Match(($bootOut -join "`n"), '"session_id"\s*:\s*"([0-9a-fA-F-]{8,})"')
    if (-not $m.Success) { $m = [regex]::Match(($bootOut -join "`n"), '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') }
    if ($m.Success) {
        $ReviewSessionId = $m.Groups[1].Value
        Set-Content -LiteralPath $sessionFile -Value $ReviewSessionId -Encoding ASCII
        Write-Output "BOOTSTRAP_OK: review session = $ReviewSessionId (saved to .claude/.codex-review-session)"
    } else {
        Write-Output "BOOTSTRAP_FAIL: 自举失败,无法解析 session id -> 上层请改用 Claude 子代理回退评审."
        exit 4
    }
}

# ---- Collect tracked diff ----
$diffUnstaged = Get-GitText @('diff')
$diffStaged   = Get-GitText @('diff', '--cached')

# ---- Collect untracked NEW files (triple narrowing: ext allowlist + name denylist + secret scan + caps) ----
$maxPerFile = 20000; $maxTotal = 120000; $maxFiles = 40
$codeExt = @('.ps1','.psm1','.c','.h','.cpp','.hpp','.cc','.cxx','.py','.js','.ts',
             '.json','.md','.txt','.yaml','.yml','.toml','.ini','.cfg','.cmake','.mk',
             '.s','.ld','.sh','.bat','.cmd')
$sensitiveRe = '(?i)(\.env($|\.)|secret|token|credential|password|id_rsa|\.key$|\.pem$|\.pfx$|\.log$)'
$secretContentRe = '(?im)(-----BEGIN [A-Z ]*PRIVATE KEY-----|AKIA[0-9A-Z]{16}|(api[_-]?key|secret|password|passwd|token)\s*[:=]\s*[''"]?[A-Za-z0-9_\-\.]{16,})'
$untrackedList = Get-GitText @('ls-files', '--others', '--exclude-standard')
$untrackedBlocks = ''; $untrackedTotal = 0; $untrackedCount = 0; $untrackedSkipped = @()
if (-not [string]::IsNullOrWhiteSpace($untrackedList)) {
    foreach ($rel in ($untrackedList -split "`n")) {
        $rel = $rel.Trim(); if ($rel -eq '') { continue }
        if ($rel -ieq '.claude/codex-intent.md') { continue }   # intent shown separately; excluded from fingerprint
        if ($rel -match '(?i)((^|/)(zz_|~\$)|(^|/)(tmp|out|build|debug|release)/)') { $untrackedSkipped += "$rel(tmp)"; continue }
        $ext = [System.IO.Path]::GetExtension($rel).ToLowerInvariant()
        if ($codeExt -notcontains $ext) { $untrackedSkipped += "$rel(ext)"; continue }
        if ($rel -match $sensitiveRe) { $untrackedSkipped += "$rel(sensitive-name)"; continue }
        if ($untrackedCount -ge $maxFiles -or $untrackedTotal -ge $maxTotal) { $untrackedSkipped += "$rel(cap)"; continue }
        $full = Join-Path $cwd $rel
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $item = Get-Item -LiteralPath $full -ErrorAction SilentlyContinue; if ($null -eq $item) { continue }
        if ($item.Length -gt 200KB) { $untrackedSkipped += "$rel(too-big)"; continue }
        $content = $null
        try { $content = Get-Content -LiteralPath $full -Raw -Encoding UTF8 -ErrorAction Stop } catch { $content = $null }
        if ($null -eq $content) { $untrackedSkipped += "$rel(binary)"; continue }
        if ($content -match $secretContentRe) { $untrackedSkipped += "$rel(secret-content)"; continue }
        if ($content.Length -gt $maxPerFile) { $content = $content.Substring(0, $maxPerFile) + "`n...(truncated)" }
        $untrackedBlocks += "`n### 新增文件(未跟踪) / New untracked file: $rel`n``````" + "`n$content`n``````" + "`n"
        $untrackedTotal += $content.Length; $untrackedCount++
    }
}

# ---- Guard 2: nothing changed ----
$diffAll = ($diffUnstaged + "`n" + $diffStaged + "`n" + $untrackedBlocks).Trim()
if ([string]::IsNullOrWhiteSpace($diffAll)) { Write-Output "NO_DIFF: 工作区无改动,跳过审查."; exit 0 }

# ---- Guard 3: fingerprint dedup ----
$hashFile = Join-Path $cwd '.claude\.codex-last-reviewed.hash'
$sha = [System.Security.Cryptography.SHA256]::Create()
$curHash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($diffAll))).Replace('-', '')
if (Test-Path $hashFile) {
    $prevHash = (Get-Content -LiteralPath $hashFile -Raw -ErrorAction SilentlyContinue).Trim()
    if ($prevHash -eq $curHash) { Write-Output "DUP: 改动与上次审查相同,跳过."; exit 0 }
}

# ---- Guard 4: atomic concurrency lock ----
$lockFile = Join-Path $cwd '.claude\.codex-review.lock'
function New-LockStream([string]$path) {
    try { return [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None) }
    catch { return $null }
}
$lockStream = New-LockStream $lockFile
if ($null -eq $lockStream) {
    $steal = $false
    try { if (((Get-Date) - (Get-Item -LiteralPath $lockFile).LastWriteTime).TotalMinutes -ge 15) { $steal = $true } } catch { }
    if ($steal) { Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue; $lockStream = New-LockStream $lockFile }
    if ($null -eq $lockStream) { Write-Output "LOCKED: 已有审查在进行,跳过本次."; exit 0 }
}
try {
    $pidBytes = [System.Text.Encoding]::ASCII.GetBytes([string]$PID); $lockStream.Write($pidBytes, 0, $pidBytes.Length); $lockStream.Flush()
} catch { }

try {
    # ---- Read intent ----
    $intentPath = Join-Path $cwd '.claude\codex-intent.md'
    $intentNote = ''
    if (Test-Path $intentPath) {
        $intent = (Get-Content -LiteralPath $intentPath -Raw -Encoding UTF8)
        $intentMtime = (Get-Item -LiteralPath $intentPath).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        $intentBlock = "## 本次改动意图 / Intent (.claude/codex-intent.md, updated $intentMtime)`n`n$intent"
    } else {
        $intentBlock = "## 本次改动意图 / Intent`n`n(未提供意图文件,请基于下方改动自行推断目的与风险点 / infer from the diff.)"
        $intentNote = ' WARN: no .claude/codex-intent.md'
    }

    # ---- Assemble context ----
    $branch = (Get-GitText @('rev-parse', '--abbrev-ref', 'HEAD')).Trim()
    $head   = (Get-GitText @('log', '-1', '--oneline')).Trim()
    $stat   = Get-GitText @('diff', '--stat')
    $statCached = Get-GitText @('diff', '--cached', '--stat')
    $maxDiffChars = 180000
    $trackedDiff = ($diffUnstaged + "`n" + $diffStaged).Trim()
    $truncNote = ''
    if ($trackedDiff.Length -gt $maxDiffChars) { $trackedDiff = $trackedDiff.Substring(0, $maxDiffChars); $truncNote = "`n`n> WARN: tracked diff truncated at $maxDiffChars chars." }
    $untrackedSection = if ([string]::IsNullOrWhiteSpace($untrackedBlocks)) { "(无新增未跟踪文件 / none)" } else { $untrackedBlocks }
    $skipNote = if ($untrackedSkipped.Count -gt 0) { "`n> 已跳过(安全/上限) / skipped: " + ($untrackedSkipped -join ', ') } else { '' }

    $context = @"
# 待审查改动 / Change to review (auto-submitted by Claude Code)

- 分支 / branch: $branch
- HEAD: $head

$intentBlock

## 变更概览 / Overview (git diff --stat)
未暂存 / unstaged:
``````
$stat
``````
已暂存 / staged:
``````
$statCached
``````

## 已跟踪改动 / Tracked diff (unstaged + staged)
``````diff
$trackedDiff
``````
$truncNote

## 新增未跟踪文件全文 / Untracked new files
$skipNote

$untrackedSection

---
请基于「改动意图」+ 全部改动做只读审查:正确性 bug、边界条件、并发/时序、与约定不符、安全隐患;
按严重程度排序,逐条给 文件:行号 + 修复建议。Be terse. You are READ-ONLY: do not modify files or
run state-changing git commands. The full change is embedded above; you normally need not run commands.
"@
    $ctxFile = Join-Path $env:TEMP 'codex-review-context.md'
    Set-Content -LiteralPath $ctxFile -Value $context -Encoding UTF8

    # ---- Invoke the dedicated review session (resume by id, read-only, non-interactive) ----
    $reviewOut = Join-Path $cwd '.claude\codex-review.md'
    Write-Output "RUN: 调用 Codex 审查会话 ($ReviewSessionId)...$intentNote"
    Get-Content -LiteralPath $ctxFile -Raw -Encoding UTF8 | & $CodexExe exec resume $ReviewSessionId `
        -c sandbox_mode="read-only" -c approval_policy="never" --skip-git-repo-check -o $reviewOut - 2>&1 | Out-Null

    if ($LASTEXITCODE -eq 0 -and (Test-Path $reviewOut)) {
        Set-Content -LiteralPath $hashFile -Value $curHash -Encoding ASCII   # record fingerprint only on success
        Write-Output "OK: 审查完成 -> .claude/codex-review.md (context: $ctxFile)"
    } else {
        Write-Output "FAIL: Codex 调用失败 (exit=$LASTEXITCODE)。会话可能被归档,试 'codex unarchive $ReviewSessionId';或上层改用 Claude 子代理回退。Context: $ctxFile"
        exit 4
    }
}
finally {
    try { if ($lockStream) { $lockStream.Close(); $lockStream.Dispose() } } catch { }
    Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
}
exit 0
