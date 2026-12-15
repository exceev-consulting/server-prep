@AGENTS.md

## Claude Code only

- `CLAUDE.local.md` (site-specific context, see AGENTS.md) is loaded automatically.
- Call the skills with `/name`: `/new-server`, `/audit-review`, `/monitoring`, `/add-step`.
- `.claude/settings.json` holds the permissions: the read-only commands allowed without asking, the files the Read tool may not open (every `*.conf`, reports, `.env`, keys, `/etc/server-prep/` and the Telegraf secrets; a shell command can still read some of them, so the Safety rule in AGENTS.md applies) and no `git push --force`. It also runs the two hooks of *Agent hooks* in AGENTS.md: the Bash guard before each command and the ShellCheck run after each `.sh` edit. A session that is already running may keep the hooks it started with: test a change to them in a new session, or with `tests/claude-hooks.sh`. Personal overrides go in the gitignored `.claude/settings.local.json`.
