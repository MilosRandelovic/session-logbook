# Changelog

Notable changes to Logbook are recorded here. It was called Session Logbook up to 1.0.2.

## 2.0.0

Logbook showed which agent works on which branch, and everything after that took another program: to see what the agent changed, answer it, commit, push and clean up. All of it now happens in one window, for every repository that you work in with agents, and the agents follow the rules that you set there.

- Session Logbook is now **Logbook**: the app, its bundle identifier, its data folder, its Keychain entry, its MCP server, its plugins and the environment variable `LOGBOOK_DATABASE_PATH` (before, `SESSIONLOGBOOK_DATABASE_PATH`) all use the new name. Nothing stored or installed under the old name is read, moved or removed: the app starts with an empty database unless `~/Library/Application Support/SessionLogbook` is moved to `~/Library/Application Support/Logbook` while neither version is running, and settings, pinned themes, the GitHub token and the agent integrations are set up again.
- Workspaces and their repositories are defined in `~/.config/logbook/config.yml`, shared by the app and the MCP server and edited as a form or as text in **Settings → Workspaces**. Logbook no longer searches workspace folders for repositories, and reports workspaces added before as missing their configuration until the file exists. Once it does, workspaces added before that are not in it are removed from Logbook.
- The window has two tabs. The new **Repositories** tab lists every repository of the configuration file with its branch, uncommitted changes, commits to pull and push and the agent working in it, with its worktrees beneath it, and shows the files, history and branches of the one you select. **Activity** has the themes and sessions, and **Open** on a claim shows where it works. Its list of repositories is gone, as the new tab takes its place.
- A repository opens in a tab of its own with a double-click. It has the checkouts, sessions, branches, stashes and tags of the repository in its sidebar, and shows the commits of a branch and everything they change compared with the default branch.
- **File Status** stages, unstages and discards files, hunks and single lines, and commits or amends the last commit, with your own Git configuration and hooks. ⌘Z undoes each of these. Uncommitted changes can be staged and discarded in **History** too.
- A checkout can be fetched, pulled, pushed, published and brought up to date with the default branch. The buttons beside the name of a workspace fetch all of its repositories, pull those checkouts that are behind, have no commits of their own and in which nothing is going on, and clean up its merged worktrees. **Merge** shows which files would conflict before it starts, and conflicts are solved in the window.
- The branch below the name of a repository is a menu that checks out another one. New branches get a worktree of their own, in the folder that the configuration names for it. Changes can be stashed, and stashes applied and deleted.
- Fetching gets every tag of the main remote without touching those that are here, and the list of tags says which are only here, moved or deleted on the remote. A commit in **History** can be tagged, and a tag pushed, deleted here or replaced with the one on the remote.
- Clean Up keeps the branches that the configuration protects, and committing on one or pushing it asks first.
- What an agent did on a branch can be reviewed: comment on its lines, send the comments to its session, see its answers, and tick the files you have looked at.
- A repository whose remote isn't the one in the configuration file is marked, and either the file or the repository can be changed to match. A listed repository that isn't on this Mac can be cloned.
- The checks that the configuration lists for a repository run in any of its checkouts, after asking, and their output is shown and can be sent to the session there.
- **History** can be searched by message, author, path and contents. **Blame** shows which commit each line of a file comes from and what it was before, and a file has a history of its own. Keywords, strings and comments in code have colours.
- The MCP server tells agents which repositories there are and which rules you set for them, makes worktrees where the configuration wants them, and lets agents ask for a review, read and answer your comments and read the results of your checks.
- ⌘K searches repositories, worktrees, branches with unfinished work, sessions and commands, and opens what it finds in a tab.
- The `logbook` command opens the repository or worktree of the current folder, or of another one, as a tab, and offers to add a repository that isn't listed.
- There is one main window. After closing it, **Window → Logbook** or the command brings it back with the tabs it had.
- **Rescan Workspaces** (⌘R) takes the place of **Refresh Logbook** and always scans again, however recent the last scan is.
- A branch without a checkout that is merged on `origin` and not pulled yet no longer counts as unclaimed work, in the app and in what the MCP server lists.
- A branch whose last commit has a message that isn't UTF-8 no longer hides all branches of its repository.
- Files that your own Git configuration ignores in every repository no longer count as changes.
- The default branch of a repository is found also when only `origin` has it.
- A scan reads several repositories at the same time, so a long list appears sooner.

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
