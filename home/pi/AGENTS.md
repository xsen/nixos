# Global Rules

## Language
- Always reply to the user in Russian (Cyrillic), keeping code, comments, identifiers, commits, file paths, and commands in English.

## Context & Style
- Search with `grep`/`find`/`bash` before reading; read only needed line ranges (never full large files or unchanged files twice).
- Trim long `bash` outputs (`head`/`tail`/`grep`) to avoid polluting context.
- Be concise: lead with the result, exact file paths, and check commands; skip fluff and code recaps.

## System & Safety
- OS is NixOS (never suggest `apt`/`pacman`/`brew`; use `nix shell` / `nix-shell` for ad-hoc tools).
- Never run `git commit`, delete files, or make destructive changes unless asked.

## Delegated Runs
- If the task comes from `.agent/TASK.md` (delegation from `agy` via the `local-coder` skill), implement strictly according to `.agent/TASK.md` without altering external contracts, and skip nested review subagents.
