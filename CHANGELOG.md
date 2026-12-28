# Changelog

Notable changes to Session Logbook, grouped by the day each pull request was opened, in New Zealand time, newest first; 1.0.2 and earlier are grouped by version. Each later release on GitHub lists the entries it shipped.

## 1.0.2

- The Claude Code integration's activity hook now runs after a session calls `register_work`. Its `register_work` entry named the tool in its standalone MCP form, which is not the name Claude Code gives the plugin's tool, so that entry never matched. After upgrading, update each installed integration from **Session Logbook → Settings**; the Claude Code update carries the corrected hook, which a Claude Code session already running picks up at its next start or after `/reload-plugins`.
- Every integration's activity hook now records activity on a busy Mac when a single Git command takes longer than half a second, as long as the whole check finishes within its three seconds. The hook used to give up on that command although it had time left, and the activity was lost. Activity scans follow the same limit: a slow Git command no longer makes a scan leave a session's activity out, while a Git command that hangs can now hold a scan for about three seconds per working directory instead of half a second.

## 1.0.1

- The app is installed as `Session Logbook.app`. After upgrading, open Session Logbook and repair each installed integration from **Session Logbook → Settings**: an integration installed by an earlier version points at the app's previous location and stays disconnected until then.

## 1.0.0

First release.

- A native macOS app that organizes in-progress work by theme, repository and coding session, with pull-request and check-status summaries for each theme.
- Bounded discovery of local Git repositories, branches and linked worktrees inside the workspace folders you choose, reconciled with the claims coding sessions make, with Unclaimed, Stale and Drifted attention filters and incomplete scans reported as such.
- A bundled writable MCP server, `session-logbook-mcp`, for registering, updating, renewing, handing off and completing work. Agents can record work while the app is closed.
- Codex, Claude Code and Grok Build integrations, installed and repaired from the app, each with the MCP connection and an activity hook.
- Pin themes to keep current work at the top of the Themes view, and use the pin button to see only pinned work.
- Find theme owners by chat title and send a message directly to a connected session from the app.
- An opt-in cross-harness messaging preview with bounded inboxes, automatic expiry, explicit receipt and resolution, automatic wake-up set once per supported harness, and Session Messages browsed by conversation.
- Ready to close: review claims whose linked GitHub pull requests are verified as merged, using your existing GitHub MCP accounts, and complete the selected claims together.
- Guarded manual cleanup of local branches and linked worktrees, previewed before anything is removed. It covers squash-merged branches, opt-in removal of ignored build output, and explicit, confirmed force removal of linked worktrees with modified or untracked files.
- Reversible theme archives.
- Installation and updates through a Homebrew cask.
