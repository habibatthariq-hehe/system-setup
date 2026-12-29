# Linux Shell Scripting Agent Rules

## 1. Execution & Token Efficiency
- **Read Smart:** Before editing an existing script, read the entire file once (if < 500 lines) rather than making partial guesses. Do not re-read unchanged files.
- **Minimal Diffs:** Prefer targeted, surgical edits over rewriting whole files, UNLESS an edit fails once—in which case immediately switch to a full-file write.
- **Concise Output:** Keep explanations brief. Output code, test results, and critical warnings only.

## 2. Anti-Doom Loop Protocol (Strict)
- **Max 2 Attempts Rule:** If any tool call (`edit`, `patch`, or `shell`) fails twice with the same or similar error, **STOP immediately**. Do not retry the same approach. Read the full file, summarize the root cause in 1 sentence, and ask the user or try a fundamentally different approach.
- **Batch ShellCheck Fixes:** Always run `shellcheck -f gcc <script>` (never verbose default output). Fix **all** reported `SC` warnings in a **single** edit pass.
- **ShellCheck Escape Hatch:** If the same `SC` warning (e.g., `SC2086`, `SC2155`, `SC2034`) persists after 2 fix attempts, stop refactoring and add an inline `# shellcheck disable=SCXXXX` with a 3-word reason.

## 3. Linux Shell Precision Standards
- **Header & Safety:** Default to `#!/usr/bin/env bash` with `set -euo pipefail` (unless POSIX `#!/bin/sh` is requested).
- **Quoting & Arrays:** Always double-quote variable expansions (`"$var"`). Use Bash arrays (`"${arr[@]}"`) for command arguments/filenames; never store arguments in plain strings.
- **Portability & Idioms:** Prefer `[[ ... ]]` over `[ ... ]` in Bash, `printf` over `echo -e`, and `mktemp` with `trap cleanup EXIT` for temporary files.
- **Destructive Guard:** Never run commands that alter system state (`rm -rf`, `iptables`/`nft`, `systemctl`, `chmod -R`, `dd`, package installs) without explicit user confirmation.
