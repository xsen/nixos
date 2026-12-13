# Global Rules

## Language
- Always reply to the user in Russian (Cyrillic), keeping code, comments, identifiers, commits, file paths, and commands in English.

## Context & Style
- Search with `grep`/`glob` before reading; read only needed line ranges (never full large files or unchanged files twice).
- Trim long `bash` outputs (`head`/`tail`/`grep`) to avoid polluting context.
- Be concise: lead with the result, exact file paths, and check commands; skip fluff and code recaps.

## System & Safety
- OS is NixOS (never suggest `apt`/`pacman`/`brew`; use `nix shell` / `nix-shell` for ad-hoc tools).
- Never run `git commit`, delete files, or make destructive changes unless asked.

## Code Review Workflow
- For non-trivial changes (>10 lines or >1 file, or complex architecture), run the `code-review` skill before presenting the result to the user.
- Exceptions:
  - Trivial fixes (<10 lines in 1 file).
  - Explicit user request to skip the review.
  - Delegated runs: if the task comes from `.agent/TASK.md` (delegation from agy via the local-coder skill, launched with `opencode run` or `pi`) — do NOT run code-review or spawn review subagents; verification is performed by the Tech Lead.
