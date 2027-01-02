---
name: logbook
description: Claim and maintain ownership of repository branches and PRs in Logbook when beginning or updating coding work.
---

Use the Logbook MCP tools to register work with `harness: grok`, the actual stable Grok session ID, repository path, current branch, theme and intended outcome. Reuse that session ID after resuming. Never borrow another session’s ID. If the current session ID is unavailable, omit it; a connection-local fallback will be used, so report that automatic hook attribution may be unavailable for that entry.

Keep the entry updated as work or PR state changes, heartbeat at meaningful milestones, and complete it when finished. Hooks report activity without renewing responsibility. Check `list_work` before claiming a branch another session may own, and treat incomplete discovery as provisional.

Call `list_repositories` for the user’s rules before working in a repository: which branches are protected and where new worktrees go. Make them with `git worktree add` in the `worktreeFolder` it names. If that folder is inside the repository and not ignored, add it to `info/exclude` in the Git folder of the repository first. When the user should look at your commits, ask with `request_review`, and keep your claim open until they are done, because they no longer see the request once it has ended; read their comments with `read_review` and say what came of each with `answer_review_comment`.

The MCP contract is maintained in the `session-logbook` repository at `docs/mcp-contract.md`.
