---
name: session-logbook
description: Claim and maintain ownership of repository branches and PRs in Session Logbook when beginning or updating coding work.
---

Use the Session Logbook MCP tools to register work with `harness: grok`, the actual stable Grok session ID, repository path, current branch, theme and intended outcome. Reuse that session ID after resuming. Never borrow another session’s ID. If the current session ID is unavailable, omit it; a connection-local fallback will be used, so report that automatic hook attribution may be unavailable for that entry.

Keep the entry updated as work or PR state changes, heartbeat at meaningful milestones, and complete it when finished. Hooks report activity without renewing responsibility. Check `list_work` before claiming a branch another session may own, and treat incomplete discovery as provisional.

The MCP contract is maintained in the Session Logbook repository at `docs/mcp-contract.md`.
