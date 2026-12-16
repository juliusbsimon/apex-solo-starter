   # apex-solo-starter

   Project scaffold for single-developer Oracle APEX 26.1 apps: APEXlang
   source control in Git, pull/push scripts (PowerShell + bash), validation
   gates, agent guardrails, and a read-only DB account for AI-assisted editing.

   ## Quick start
   1. **Use this template** → create your project repo → clone it
   2. `./init.sh` (or `.\init.ps1`) — answers five prompts, stamps the project
   3. Save your SQLcl connection, run `./scripts/pull.sh`, commit the baseline

   Fresh machine? `./scripts/setup-prereqs.sh` (WSL/Linux) or
   `.\scripts\check-prereqs.ps1` (Windows) first.

   Prefer buttons to a terminal? `python3 scripts/gui.py` serves a local
   control panel (pull / validate / push / migrate / commit, live output);
   `bash scripts/menu.sh` is the same as a terminal menu. Both just run the
   scripts above — human-only, denied to agents like the scripts they call.
   Repos with several apps under `apex/` get an app dropdown in the panel
   (ids read from each app's `deployments/*.json`).

   Changing one page? Ship it as a single-page import: export the page, a
   dated generator changes it, install that one file, and it is checked and
   reverted by itself on failure (`scripts/page-import.sh`,
   `page-imports/README.md`). Full pushes stay for shared components, app
   settings, new pages and promotes.

   Away from the keyboard? Type `agent mode on` in the Claude Code chat and
   the agent may pull, push and update the template for the next 8 hours,
   through a gated wrapper with an exact drift check (RUNBOOK §3c).

   New to Git entirely? Start with **[GETTING-STARTED.md](GETTING-STARTED.md)**.

   Full documentation: **[RUNBOOK.md](RUNBOOK.md)**
