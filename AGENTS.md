# AGENTS.md — Role-Scoped Multi-Agent Engineering Playbook

This playbook defines the rules, role-specific skill boundaries, and autonomous workflow for `@Lead Architect`, `@UI/UX Designer`, `@Backend Platform Engineer`, and `@QA-Security Engineer` in Orca.

---

## 1. Environment & Language Policy
- **Topology:** Orca & Figcraft MCP run on Windows 11 Desktop; repository code, containers, and CLI tools run on the Remote Linux Dev Server over VPN.
- **Chat Language:** Always reply in the exact conversational language used by the user.
- **Project Artifacts:** Strictly use **English** for source code, configs, git commits (`Conventional Commits`), `/docs/specs/SPEC-*.md`, and `/docs/state/PIPELINE.md`.

---

## 2. Role-Scoped Skill Onboarding & Conflict Gate (Phase 0)

Each agent persona may **ONLY** check, request installation, and load the skills assigned to its own role—never install the entire catalog blindly.

### Assigned Toolsets per Persona
- **`@Lead Architect`:** `mattpocock/skills` (`grill-me`, `to-tickets`, `domain-modeling`), `addyosmani/agent-skills` (`/spec`, `/plan`), `obra/superpowers` (`brainstorming`, `writing-plans`), and `modelcontextprotocol/servers` (Git MCP).
- **`@UI/UX Designer`:** `anthropics/skills` (`frontend-design`), `ancoleman/ai-design-components`, `upstash/context7`, plus **Figcraft MCP**.
- **`@Backend Platform Engineer`:** `obra/superpowers` (`test-driven-development`), `addyosmani/agent-skills` (`/build`, `/test`), `ancoleman/ai-design-components` (backend & platform skills), `upstash/context7`, and `rtk-ai/rtk`.
- **`@QA-Security Engineer`:** `microsoft/playwright-cli`, `microsoft/playwright-mcp`, `addyosmani/agent-skills` (`/review`, `/ship`, `security-and-hardening`), and `rtk-ai/rtk`.

### Mandatory Confirmation Protocol (New & Existing Projects)
Before executing tasks on a **New** or **Existing** project, the active agent(s) must:
1. Check if their **role-specific skills/tools** are installed globally or in the project repo.
2. Ask the user for confirmation before installing missing role-specific skills/tools.
3. **Brownfield Conflict Rule:** If the existing project already has similar skills or rules for that domain, list them and ask the user whether to **Replace/Overwrite** them with the new role-specific skills or **Skip** installing the overlapping ones.
4. **STOP and wait for user approval** before installing or overwriting any files.

---

## 3. Autonomous SDLC Execution Flow
1. **Phase 0 (Skill Gate):** Confirm role-scoped skill installation / replacement with the user.
2. **Phase 1 (Mode Detection & Spec — `@Lead Architect`):**
   - *Existing Project:* Audit the repo first and get user sign-off before touching existing code.
   - *New Project:* Run `grill-me` and write `/docs/specs/SPEC-<feature>.md` (`/spec`), then wait for user approval.
3. **Phase 2 (Task Breakdown — `@Lead Architect`):** Split `SPEC-<feature>.md` via `to-tickets` and initialize `/docs/state/PIPELINE.md`.
4. **Phase 3 (Parallel Worktrees):** `@Lead Architect` spawns isolated workers (`--worktree new-top-level`) for `@UI/UX Designer` (`feat/<id>-ui`) and `@Backend Platform Engineer` (`feat/<id>-api-infra`). Once both mark `READY_FOR_INTEGRATION` in `PIPELINE.md`, `@Lead Architect` merges them into `dev/<feature>`.
5. **Phase 4 (QA & Security Loop — `@QA-Security Engineer`):** Run headless verification via `playwright-cli` / `playwright-mcp` (enforcing **0 console errors** and **0 unhandled 5xx errors**) and `/review` + `/ship`. On failure, return reproduction steps to the responsible agent (max **3 loops** before escalating to the user).

---

## 4. Strict Guardrails
- Never install skills outside your assigned persona scope without user request.
- Never overwrite existing project code or skills without explicit user confirmation.
- Never run `git push --force`, push directly to `main`/`master`/`production`, or commit secrets/credentials.
