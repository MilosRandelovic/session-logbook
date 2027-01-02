# Logbook

A native macOS app that shows the state of every Git repository you work in, and which coding session is responsible for which work.

Logbook combines local Git with explicit claims from coding agents. Its **Repositories** tab shows each repository with its branches, worktrees, uncommitted changes and history. Its **Activity** tab shows what work exists across them, which session is responsible for it, and which discoveries still need to be claimed.

A **workspace** is a folder and the repositories listed under it. A **theme** is a workstream spanning repositories. A **claim** is a durable work item owned by a coding session; a **discovery** is a branch or worktree found locally, whether or not it has been claimed. **Unclaimed** means no open claim matches a discovery. **Drifted** flags work that continued after its owner's last deliberate heartbeat; **Stale** flags work with no recent matching activity. The timing rules are described under Workspaces and discovery below.

## Features

- Every repository in one list, grouped by workspace, with its branch, uncommitted changes, commits to pull and push, and the agent working in it
- Linked worktrees under their repository, each with who works there or what is left of it
- A tab for any repository you open, with its sessions, checkouts, branches, stashes and tags beside their files and history
- A search with ⌘K for repositories, worktrees, sessions and branches with unfinished work, which opens what you pick in a tab
- A `logbook` command that opens the repository or worktree you are in
- Staging by file, hunk or line, and committing, pulling, pushing, merging and stashing, with undo for what you discard or commit
- Reviews of what an agent did on a branch, with comments on its lines that go to the session and come back answered
- Repositories that differ from the configuration: one with another remote is changed or noted as an exception, and one that is missing is cloned
- The checks of a repository, such as its tests, run in any of its checkouts
- A history search over messages, authors, paths and contents, and the commit each line of a file comes from
- Conflicts shown before a merge starts, and solved side by side
- New branches in worktrees of their own
- One history graph for all checkouts of a repository, with their uncommitted changes at the top, and the files and differences of each commit
- First-class **Themes** and **Sessions** views of the work in them
- Cross-repository pull-request and check-status summaries for each theme
- Collapsible Themes and Sessions with persistent, view-specific sorting
- Choose **Pin Theme** from a theme’s menu to keep it above other matching themes. Use the pin button above the themes in **Activity** to show only pinned themes. Pins persist across launches and follow your workspace, scope, search, and attention filters.
- Separate pull-request, local-branch, and worktree information per repository
- Workspaces and repositories defined in one configuration file, edited as a form or as text
- Discovery of each listed repository's branches, linked worktrees, dirty state, upstreams, and detached worktrees
- Reconciliation between discovered Git work and active MCP session claims
- Current, archived, and all-work scopes
- Reversible theme archives independent of session completion
- Explicit PR numbers and states, with verified main-checkout or linked-worktree indicators
- Guarded manual cleanup of local branches and linked worktrees
- Unclaimed, stale, and drifted attention filters
- Search across themes, repositories, paths, branches, pull requests, sessions, harnesses, statuses, and discoveries
- Persistent workspace ordering and removal
- SQLite WAL storage designed for concurrent app and MCP-process access
- Codex, Claude Code and Grok Build integrations with a bundled MCP server and activity hooks
- A bundled writable MCP server with which agents register, update, hand over, complete and list their work, look up repositories and their rules, ask for reviews and answer them, and read how the checks went
- Native app versioning and an About window

## Install

Logbook requires macOS 14 or later.

```sh
brew tap MilosRandelovic/session-logbook
brew trust MilosRandelovic/session-logbook
brew install --cask session-logbook
```

Homebrew installs `Logbook.app` and places the bundled `logbook-mcp` executable and `logbook` command on your `PATH`.

## Set up agent access

On first launch, Logbook offers to install its Codex, Claude Code and Grok Build integrations. You can also install or update them later from **Logbook → Settings**. Codex and Claude Code use their supported plugin marketplaces. Grok uses its local-plugin installer; **Install & Trust** explicitly trusts the bundled plugin and enables its MCP connection and activity hook. Grok uses the plugin name `logbook-grok` so it can load alongside the Claude integration. The MCP server is named `logbook`. Repair reinstalls only the plugin staged by this app; a conflicting plugin or a shared plugin repository requires manual resolution in Grok.

Codex and Claude Code installation checks the harness's plugin and marketplace lists before replacing staged integration files. If those lists are unreadable or ambiguous, it leaves the existing staged files in place. Claude Code reuses a marketplace whose declared directory source matches the staged integration; its cache location does not determine that identity. If the source changes, Logbook checks that removal will not uninstall another plugin from its marketplace, verifies the new source after replacement, then reinstalls its own plugin. A failed check after a marketplace change may require another repair attempt.

The plugins contain both the MCP connection and a lightweight activity hook. Codex requires you to review and approve a newly installed hook before it runs; Logbook does not bypass that trust step.

Harness commands launch MCP subprocesses with independent stdio connections sharing the same durable database. The server uses a harness-provided session ID when one is available; otherwise it creates a stable ID for that server instance. The desktop app does not need to be running for agents to record work.

### MCP tools

- `register_work` — claim a repository branch and describe its intended outcome
- `update_work` — update status, theme, summary, pull-request information, or check status
- `heartbeat` — renew a session's responsibility for an entry
- `observe_activity` — record local harness activity without renewing the entry's deliberate heartbeat
- `handoff_work` — transfer responsibility to another coding session
- `complete_work` — close an entry as completed or abandoned
- `list_work` — inspect current or historical entries
- `list_repositories` — look up the repositories of the configuration file with their checkouts, and the rules you set for each: protected branches, where worktrees go and which checks you run
- `request_review` — ask you to review what a branch changes
- `read_review` — read your comments
- `answer_review_comment` — say what came of a comment, and in which commit
- `read_checks` — read how the checks went that you ran last in a checkout

Pull-request and check metadata is supplied by the session that owns the work. The app separately queries GitHub during [reviewed claim completion](#reviewing-claims-that-are-ready-to-close).

Use `list_work` for activity reconciled with local Git and harness observations, and treat incomplete scans as provisional. See the canonical [MCP contract](docs/mcp-contract.md) for mutation acknowledgements, ownership, filtering and scan completeness.

## Finding and messaging a session

Themes show their owning sessions even when collapsed. Expand a theme and click the session badge on a work item to message its owner. The Sessions view has the same action beside each session. Search matches chat titles as well as harness names and session IDs.

Codex supplies titles through its local title index. During workspace discovery, verified Claude Code sessions can supply a custom or generated chat title, and Grok sessions can supply their generated title. Sessions using any harness can set `sessionTitle` on `register_work` or `update_work`. Give the chat its visible title, or choose a short descriptive name when the harness does not expose one. The same title follows that session across repositories and themes. An untitled session displays its ID.

## Workspaces and discovery

Workspaces and their repositories are defined in one file, `~/.config/logbook/config.yml`, which the app and the MCP server both read:

```yaml
version: 1

workspaces:
  - name: personal
    root: ~/dev/personal
    defaults:
      remote: git@github.com:me/{name}.git
      worktrees: .worktrees
      protected: [main]
    repositories:
      - website
      - name: notes
        remote: none
      - name: app
        remote: git@example.com:me/app.git
        checks: [make test]
```

A repository is named by its folder below `root`, and its own `remote` and `protected` replace the workspace's defaults; `checks` is set per repository only. In the workspace's `remote`, `{name}` stands for the repository's name. Logbook looks at the listed repositories and their worktrees only; it does not search folders for others. `worktrees` is the folder for [new worktrees](#branches-and-worktrees), inside each repository or starting with `/` or `~/`; without it that is `.worktrees`. In a folder outside the repositories, each repository gets a folder with its name. Clean Up keeps the branches in `protected`, and committing on one or pushing it asks first. A star stands for any text there, so `release/*` is every branch that begins with `release/`. Logbook runs the [checks](#run-the-checks) only when you ask it to, and compares `remote` with the [remote each repository has](#when-a-repository-differs-from-the-configuration).

**Logbook → Settings → Workspaces** edits the same file as a form, and **Edit as Code** shows its text. A change in the form touches only the lines it is about, so your order and comments stay. A comment belongs to the workspace or repository directly below it, or to the one above when it is indented under that one, and it moves and is removed with it. To rename a repository, use **Edit as Code**. Adding a workspace, there or with the button beside **Workspaces**, lists the repositories found up to four levels below the folder you choose. A folder that is itself a repository isn't offered, so choose the folder above it. Edits made in another editor are picked up while Logbook runs.

If the file has a mistake, Logbook names the line and keeps using what it loaded before. When Logbook was opened with that mistake in the file, it knows only the workspaces from before, takes every branch for a protected one, and makes no worktree, because the file says where they go, until it can be read. Once Logbook has loaded workspaces, a missing or blank file is reported in the same way, and the sidebar doesn’t change workspaces until it is back. If the file is lost, add your workspaces again in Settings: the first one starts a new file, and Logbook keeps only the workspaces that file lists. To remove them all, leave an empty `workspaces` list. On a first launch there is nothing to report, and adding a workspace creates the file.

The file uses a small part of YAML: mappings and lists on their own lines, one-line lists such as `[main]`, quoted text and comments. Set `LOGBOOK_CONFIG_PATH` to use another file.

A `root` that is a symlink is resolved when Logbook first loads it. If the link later points elsewhere, remove the workspace and add it again to accept the new target; the removal has to be saved and loaded before you add it again. A root that isn't on this Mac is shown as such and used as soon as it appears; until then the scan stays incomplete.

In **Activity**, select a workspace to filter Themes, Sessions, search results, counts, and attention filters to that root. Select **All Workspaces** to clear the filter. The **Repositories** tab has its own choice of workspaces in the view options.

Drag the workspace rows in **Activity** to reorder them. To remove a workspace, right-click its row and choose **Remove Workspace…**, or select it and use **Remove Workspace…** from the File menu, which names the one it removes. Logbook asks first, because everything that the configuration file says about the workspace goes with it. The folder stays as it is.

Discovery queries Git for branch, worktree, commit, and status information and reads dirty-file modification times. Git may read repository contents while answering those queries. Discovery refreshes periodically and when **Rescan Workspaces** is used. A repository can report a linked worktree outside the workspace roots; Logbook may display that metadata, but it never inspects the external location.

Discovered branches remain marked **Unclaimed** until an open MCP entry matches their effective repository or worktree identity and branch. An explicit worktree claim requires an actual discovered checkout path; a repository-level claim does not. For claimed work, the app and MCP readers combine persisted activity reported by the Codex, Claude Code and Grok hooks with read-only inferred activity from a bounded Git scan and recent task metadata from the harnesses' local session stores. This lets tasks that were already open when an integration was installed contribute activity without being restarted. Historical transcript activity is credited only when a current stable configured workspace authorizes the checkout and checkout evidence shows it occurred on the current branch. The precise attribution and chronology rules are in [AGENTS.md](AGENTS.md).

MCP claims outside configured workspaces remain path metadata. Hook writes require a configured workspace and a matching current checkout. A configured `root` that is a symlink remains a recognized alias for its canonical workspace. When a previously loaded fixed workspace is unavailable, its claims remain visible in workspace filters and counts, but no filesystem activity is inferred until its original folder is restored. A missing or unresolved child path also retains its claims in those filters and counts under a stable configured root, without discovery or inferred activity. A child path that resolves outside a stable configured root is excluded from that workspace's display. Legacy workspace paths remain inert until the configuration names the folder and it exists. Older claim paths that are relative or contain NUL remain literal metadata and receive no discovery or activity credit.

The Git scan considers commit timestamps and modification times for dirty files. Ordinary staged and unstaged deletions remain dirty without a file timestamp; the scan does not invent when a deletion occurred. The harness fallback separately enumerates recent metadata files in the fixed `~/.codex/sessions`, `~/.claude/projects` and `~/.grok/sessions` stores, which may be outside configured workspaces. It refuses redirected store roots before recursion and only credits recorded working directories inside configured workspaces. The precise traversal rules are in [AGENTS.md](AGENTS.md).

The sidebar of **Activity** always shows the state of the scan. Those of the other tabs show it only while repositories could not be read or there is a problem with the configuration file or the database, and keep it there while the next scan runs. It is **Ready** after a completed scan without unexpected omissions, **Activity limited** when branch inventory is available but some activity evidence could not be verified, and **Scan incomplete** when repositories, branches or worktrees could not be inspected, or no scan has completed for the current workspaces. Click either warning for details grouped by location and a Reload button. The details stay within reach while the next scan runs, and **Reload** works again once it has ended. The triangle beside a workspace lists only what could not be read there. Saved claims remain available; activity-based indicators and missing discoveries are provisional when the relevant evidence is unavailable. Reload retries the configured workspaces, but a moved folder or unverifiable historical session may need attention before the warning clears.

An entry becomes **Drifted** when work has continued after its last deliberate logbook heartbeat and the session has had an hour to update it. It becomes **Stale** only when neither the entry, its harness, nor its matching Git work has shown activity for 48 hours. Neither state completes or abandons work automatically. All attention filters remain visible, including when their count is zero.

## Repositories

The **Repositories** tab lists the repositories of the configuration file by workspace, each with its linked worktrees beneath it. The button with two sliders opens the view options, which choose the repositories by worktrees, workspace, checked out branch, agent and remote, and sort them. Filters in use appear below the search field until you remove them.

- **↓** counts commits on the branch's upstream that are not in your checkout, and **↑** counts commits that are only here. A branch is published when it follows a branch of its own on a remote. One that isn't counts what the default branch doesn't have. Logbook fetches only when you ask it to, so the numbers are as old as the last fetch, pull or push.
- **✎** counts uncommitted changes, and **⚠** files with conflicts.
- **Merged** means that the default branch, here or as last fetched from `origin`, has every commit of the branch. A branch that was only just created isn't called merged: it has to be published, or to have had a commit of its own.
- **Active** means that a session's claim says it is working there and isn't stale, or that an agent's session was active there within the last hour.

Select a repository or a worktree for its details: **File Status** shows its uncommitted files and **History** the commits of all checkouts of the repository in one graph. The main checkout also has **Branches**, with the local and remote branches, and a worktree has **Against main**, which is named after the default branch. It shows every file the branch changed since it left the default branch, as far as it is committed, its commits, how many it is ahead and behind, and which files would conflict if the default branch were merged now. While a session works in a checkout, **Run Checks** above its files [runs the checks](#run-the-checks) there, and **Message…** writes to the session if it has a claim. Double-click a row, or press Return or **Open in Tab**, to [open the repository in a tab](#opened-repositories). The arrow keys move through the repositories, the commits and the files, and through the sidebar of an opened repository. Right-click a repository or a worktree and choose **Clean Up…** to remove branches and worktrees that are no longer needed.

The buttons beside the name of a workspace are for everything that is listed below it, so only for what the search and the filters leave. The arrows fetch the main checkouts, which also updates what is known about their worktrees. **↓** pulls every checkout that is behind, except for those with commits of their own, which need a merge, and those where a session is at work. The bin opens the list of merged worktrees to clean up. If something doesn't work in some of them, a note under the name says in which.

The **+** button adds a repository to the workspace whose folder it is in, or adds a workspace. A repository that a claim names but the file doesn't list appears under **Not in config**, with a button to add it. To take one off the list, right-click it and choose **Remove from Workspace**; its folder stays.

### When a repository differs from the configuration

**⚠ Remote** marks a repository whose remote isn't the one in the configuration file. The remote compared is `origin`, or the first one of a repository without an `origin`; a user name or password for a web server in the address is neither shown nor compared. Logbook shows both addresses: **Keep This** saves the one the repository has as an exception for it, and **Switch** gives the repository the one of the configuration file, which **Undo** takes back. Until you choose, both stay as they are. **Decide Later** hides the question until Logbook is started again, or you right-click the repository and pick **Choose Remote…**.

A listed repository that isn't on this Mac has **Clone**, which gets it from that address with your own Git configuration. It appears in its place when it is complete. If you have it in another folder of the same workspace, **Find It on This Mac…** changes the entry to that folder and keeps its settings.

### Find a commit and where a line comes from

The search field above **File Status** and **History** finds commits by their message, author, paths and contents, and by the beginning of their hash. **Search in** narrows that down. What you type is taken literally, in upper or lower case, and marked wherever it was found. Contents are those a commit added or removed.

**Blame**, above a file's changes and in its menu, shows the whole file with the commit each line comes from. Pick a line and choose **Blame Before This Commit** to see what was there before, or **Show Commit** to go to it in the history. **History of This File** lists the commits that changed the file, also those from before it was renamed.

### Stage and commit

**File Status** has the changed files in two lists: what the next commit takes, and what it leaves out. The checkbox of a file, or the space bar, moves it from one to the other. The Delete key discards the picked file. A file can be in both, when only a part of its changes is staged. The buttons above each hunk stage or discard that hunk. All of this works in **History** too, in the row with the uncommitted changes of a checkout. Click a changed line to stage or discard only that line; with Shift the lines up to it are picked as well, and with Command it is added to the picked ones. With the keyboard, the arrow keys move from line to line and the space bar picks one. A file that goes through a filter of your own Git configuration, such as one in Git LFS, can only be staged or discarded as a whole.

Write the message in the field at the bottom and press **Commit** or ⌘Return. Git makes the commit with your own configuration, so your hooks, filters and signing key apply, and what a hook says when it refuses a commit appears above the message. **Amend Last Commit** puts what is staged into the last commit instead, as long as no remote has that commit. Logbook commits only on the branch you see, and amends only the commit you chose, so it refuses when somebody else was faster.

Nothing asks before it discards something, because it can be undone. What Git ignores in a new folder stays when the folder is discarded. **Undo**, which appears at the bottom, and ⌘Z bring back what was discarded, and take back a commit or what was staged, one step at a time and the newest first, for as long as Logbook is running. ⌘Z does so only in what the window shows, so that nothing changes where you can't see it. Commits and what was staged can't be taken back any more after a push, after a stash was applied or a merge cancelled, and after anything that brings in other commits or another branch for good. What was discarded can still be brought back then. Logbook refuses to undo something that has changed since, so that it doesn't overwrite newer work. What was discarded waits in the repository's Git folder under `logbook-discarded` for two weeks.

### Pull, push and merge

The buttons beside the name of a checkout exchange its commits. **Pull** takes what the branch's upstream has, **Push** sends your commits, and **Publish** does so for a branch that isn't on a remote yet. That includes a branch that follows one of another name, which usually is the one it was made from. Both send only the branch you see, and refuse when another one is checked out by then. **Update** is for a branch that isn't published: it fetches, and then shows how the default branch would be merged into it. **Fetch** only looks at what the remotes have. Both **Fetch** and **Pull** also get the [tags](#tags) that are missing here. Logbook never forces a push. When both sides have new commits, **Pull** shows how the two would be merged before it does anything. Logbook doesn't put your changes aside for a merge or a rebase, also when Git's `merge.autoStash` or `rebase.autoStash` is set, and refuses when they would be in the way.

**Merge** merges another branch into the one that is checked out, rebases onto it, or stages its changes as one. The sheet first tries the merge without touching your files, and names the files that would conflict. It also says when the branch it merges into is protected. A rebase isn't started when it would conflict, and one that stops at a conflict all the same is cancelled, which leaves the branch as it was.

Conflicts are listed first in **File Status**. Each shows both versions of every place to solve: take one, take both, or open the file in your editor and choose **Mark as Solved**. Once every file is solved, **Commit Merge** finishes. **Cancel Merge** asks first, because what you have solved by then is lost. Merges, cherry-picks and reverts that were begun elsewhere can be finished here too; a rebase can't, so finish it in the terminal.

### Branches and worktrees

**Branch**, and the **+** beside **Checkouts** and **Branches** in an opened repository, make a branch. It gets a worktree of its own unless you choose otherwise, named after the last part of the branch's name. Git is told to leave that folder out of the main checkout's changes, without changing `.gitignore`. Right-click a branch to check it out, in the main checkout or in a worktree, or to merge it.

The branch below the name of a repository is a menu with the other ones. It checks out a local branch, or makes one from a branch on a remote. A branch can only be checked out in one place, so one that is checked out elsewhere takes you there.

### Review what an agent did

**Against main** is where you review a branch. Click a line to comment on it, or press the space bar on the one that the arrow keys lead to, and tick the files you have looked at; a file you ticked is new again once the branch changes it further. A session can ask for a review with a note about what to look at, which appears above the files and beside its worktree.

Nothing you write reaches the session before you press **Send Comments**, whose button has their number, such as **Send 2 Comments**. They arrive as one message in its [inbox](#cross-harness-messages-preview), and a session without an open inbox finds them when it reads its review. Its answers appear under your comments, with the commit that solved each. **Finish Without Comments** tells it that you have none. When no session works on the branch, the button copies them instead. A request shows in **Activity** too, beside the claim of the session that asked. A comment that you delete is gone for good, so Logbook asks first.

### Run the checks

A checkout has **Checks** when the configuration file lists some for its repository. **Run Checks** runs them there one after another with your login shell, and shows what each printed, beginning with the first that failed. The result names the commit that was checked out when they started. A check that goes on for longer than an hour is ended. Because they are commands, Logbook shows them and asks before it runs them for the first time, and again whenever they change. Agents can't start them, but they can read how the last run went, and **Send Output** puts what a failed check printed in a session's inbox.

### Stashes

**Stash** puts all uncommitted changes of a checkout aside, new files included. The stashes of a repository are in the sidebar of its tab, where each can be applied to the checkout you looked at last, and deleted. A deleted stash can be brought back with **Undo**, but not one that went with **Apply and Delete**.

### Tags

A fetch gets every tag that the main remote has and your repository doesn't, which is `origin` or the first remote of a repository without an `origin`. It never changes or deletes a tag that is here, and doesn't fail because one was moved on the remote. A repository that Git is set to fetch without tags (`tagOpt = --no-tags`) gets none, and a shallow clone isn't made deeper for them.

From the first fetch on, Logbook says how your tags differ from those on the remote. That is as old as the last fetch.

- **Only here**: the remote doesn't have the tag. **Push Tag…** sends it.
- **Moved on origin**: the remote has another tag by this name. Both commits are shown, and **Use origin's** takes over the one on the remote.
- **Deleted on origin**: the remote had the tag at an earlier fetch. **Delete Here** deletes it on this Mac too, and **Push Again…** sends it once more.

To make a tag, right-click a commit in **History** and choose **New Tag…**. With a message, the tag also says who made it and when, and is signed if Git is set up for that. **Undo** takes back a new, deleted or replaced tag, but not one that was pushed.

Each tag is pushed by itself, after a question, because a new tag starts a release in some repositories. A tag you make can be pushed right away when you tick that in its window. Pushing a branch never sends tags along, also when Git's `push.followTags` is set. If a commit it sent has a tag that is only here, Logbook says so and offers to push that.

### Search

Press ⌘K, or **Search** at the top right, to find what the last scan saw: worktrees, branches with work that isn't on the default branch, repositories, and the sessions in them. The words can come from a name and from what it is in, in any order: the workspace for a repository, and the repository for everything else. Each section shows its best five. Return opens the picked result in its repository's tab. The search also runs commands, such as **Rescan Workspaces**.

### From the terminal

`logbook` opens the repository or worktree you are in as a tab, and `logbook <folder>` does so for another folder. It also works from a folder deep inside a checkout, and in a folder of a workspace that isn't in a repository it shows the **Repositories** tab. It does so as well in a worktree whose main checkout was in a workspace and is gone. When the repository isn't listed yet, Logbook offers to add it to its workspace. For a worktree it offers the repository the worktree belongs to, when that is in a workspace too. Logbook is also in Finder's **Open With** menu for folders, without becoming their default.

Without Homebrew, link the command from the app to a folder of yours that is on your `PATH`, such as `~/.local/bin`:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/Logbook.app/Contents/Resources/bin/logbook ~/.local/bin/logbook
```

### Opened repositories

An opened repository has a tab of its own beside **Repositories** and **Activity**. The **+** after the tabs opens another one, and the **×** on a tab or ⌘W closes it. Logbook opens the same tabs again the next time it starts. The dot on a tab is blue while a checkout of the repository has uncommitted changes, and orange while the main checkout is behind its remote.

The sidebar lists what is in the repository, and the field above it searches all of it:

- **Checkouts**: the main checkout and the linked worktrees.
- **Sessions**: the sessions with a claim in the repository, and for a month those that have finished. Select one to see its summary, where it works and when it last did something. **Show Its Worktree** goes to the checkout it works in, and **Message…** writes to the session.
- **Branches**, and a section for each remote with its branches. A branch that is checked out in a worktree shows that worktree.
- **Stashes** and **[Tags](#tags)**, each with the files it changed. The tags that aren't as they are on the remote come first, and the heading says how many those are.

The details of a checkout are those of the **Repositories** tab, with **Against main** also for the main checkout, as the branches are in the sidebar. A branch that isn't checked out has its own history and this comparison.

## Archive and local cleanup

Leftover local branches and worktree folders need a separate review from hiding a workstream. Archiving keeps session ownership and history intact while cleanup lets you inspect those resources before deciding what to remove.

Use a theme's actions menu to **Archive Theme** or **Restore Theme**. An archive applies to that theme across workspaces: Current hides its claims, Archived includes them, and All retains them. Archiving never completes a session, renews its heartbeat, deletes local files, or changes PR state. Open archived claims still own their discoveries, so those discoveries do not reappear as Unclaimed. The archive confirmation offers Clean Up First when local resources may remain.

Use **Clean Up…** from a theme's actions menu or from the context menu of a repository, a worktree or an entry. Theme cleanup covers its recorded claims across workspaces; repository cleanup inventories that repository's local branches and linked worktrees; entry cleanup targets its branch. The sheet lists recorded session owners, resource paths, and reasons unsafe targets are blocked. Nothing is selected automatically. Select resources and confirm to act; results are reported individually, so one refusal does not hide another operation's outcome.

Cleanup inspects only currently authorised workspace roots. Main checkouts, locked worktrees and submodule worktrees remain blocked. Default and base branches cannot be deleted, and neither can those that the configuration protects. Modified or untracked files block ordinary removal. The separate **Discard modified and untracked files** option permits reviewed force removal of an eligible linked worktree. Dirty linked checkouts of protected default or base branches are ineligible for force removal. Finish or abort any in-progress Git operation before force removal. The preview omits branches and checkout folders whose absence it can verify. A checkout folder that also served as the recorded repository can leave a blocked branch entry when the surviving repository cannot be verified. A stale Git worktree registration still blocks deletion of its branch. Resources in an unavailable workspace remain blocked until you restore access and reopen cleanup. Worktree removal keeps its branch unless that branch is separately selected. Branch deletion requires local ancestry proof or a verified merged GitHub PR whose head exactly matches the local branch tip and repository origin. The PR route also requires `refs/remotes/origin/HEAD` to identify origin’s default branch. Local `main` or `master` can independently prove ancestry when that reference is absent. Cleanup preserves session records and remote resources.

Stop sessions using the selected checkouts before cleanup. When you confirm, the configuration is looked at again. Grants, owners and Git state are rechecked before each operation, and worktrees are handled before branches, but these checks are not an atomic filesystem or Git snapshot. Removal has no app-level Undo; preserve files and commits first. Force removal requires explicit consent and confirmation; there is no automatic cleanup based on age.

**Open** on a claim row in **Activity** shows its checkout in the repository's tab, or its session when it has none. It is missing while the repository isn't listed or no scan has looked at it yet, and on a claim that was finished more than a month ago. Claim rows distinguish a **PR #** link and its reported state from a **Branch**. Checkout labels distinguish **Main checkout**, **Worktree**, **Not checked out**, **Missing worktree**, and **Checkout unknown**. A missing recorded checkout is not inferred from absent claim metadata, and an unavailable inventory is never treated as proof that no checkout exists. Checkout indicators reflect the last completed scan, not a live lock on another session's activity.

Cleanup can verify merged PRs for current and completed claims using your configured GitHub account. A squash merge is eligible when the PR’s branch tip exactly matches the local branch. If a worktree contains ignored files, expand its ignored-file list and enable **Include ignored files**, then select the resources and confirm removal. To discard modified or untracked files, enable **Discard modified and untracked files**, review the affected paths, select the worktree and confirm **Force Remove Selected Resources**. This permanently removes those files and any further edits to them; it does not save a backup. Ignored files still require their separate opt-in. New or changed path/status inventories require reopening cleanup. The local branch remains unless separately selected. Already-removed resources disappear from the preview.

## Reviewing claims that are ready to close

A claim can remain open after its linked PR merges. Review these claims separately to complete their Logbook records while preserving history and local resources.

Choose **Attention → Ready to close** to check the current workspace’s claims with linked GitHub PRs. For private repositories, map the repository owner to **Work MCP** or **Personal MCP** in **Settings → GitHub**. These profiles read the bearer header from the existing executable `~/.local/bin/github-work-mcp-headers` or `~/.local/bin/github-personal-mcp-headers`. Logbook remembers the owner mapping and reads the current credential when checking GitHub. Owners using another setup can still use a separate fine-grained token with read access to pull requests. **Check Again** or **Rescan Workspaces** rechecks the results; checks also repeat periodically while this filter is visible.

Choose **Clean Up Local Git…** beside a verified branch to inspect its local resources. In **Review Claims…**, you can also select several claims and open one cleanup preview. Select the worktrees and branches you want to remove, then confirm in the cleanup sheet. Claims stay open when you clean up Git. A row marked **No local branch** has no local branch to remove.

Choose **Review Claims…** to see the theme, repository, branch, session, merged PR and local evidence for each visible claim. Select individual claims or **Select All**, then choose **Close Selected**. Logbook rechecks the selection, reports skipped claims and preserves completed claims in history. This action changes only the selected Logbook records.

A claim qualifies when its linked PR merged from the same repository and branch, the branch has no open replacement PR, and its local ref is absent or matches the merged PR head. A dirty or unverifiable checkout, recorded harness activity after merge, or inaccessible GitHub repository keeps the claim out of the selection. Forks, compare links and claims without a numbered GitHub PR are outside this filter.

## Local data

The database is stored at:

```text
~/Library/Application Support/Logbook/logbook.sqlite3
```

Set `LOGBOOK_DATABASE_PATH` to use another database during development or automated tests.

The app and MCP processes access the same local SQLite database in WAL mode. MCP processes and activity hooks can continue writing while the UI is closed. Codex and Claude hooks send session identity, harness, working directory, and event type. Grok sends a complete bounded native event to the local hook on stdin; the adapter ignores other fields and passes only session identity, working directory, and harness-derived activity to the store. The harness fallback reads bounded transcript bytes in chunks, up to 2 MiB per file; those bytes can include prompts and tool data. It extracts session identity, working directory, and branch from those bytes, and takes the activity date from the opened file's modification time. Grok discovery instead reads only bounded `summary.json` files in its session store, extracting `info.id`, `info.cwd` and `last_active_at`; it does not read Grok conversation logs or use title-edit times as activity. For title display on verified sessions, the scan also reads Grok’s optional `generated_title` or up to the last 64 KiB of the already opened Claude transcript for matching `custom-title` and `ai-title` records. It checks Claude's `isSidechain` marker to filter sidechain records. The marker is used transiently and is not retained or displayed. Other fields are ignored and are not retained or displayed. For Codex chat names, Logbook also reads up to the most recent 1 MiB of `~/.codex/session_index.jsonl` and matches titles to existing Codex session IDs. A title supplied by the session takes precedence. Logbook does not upload the database.

Comments of a review, requests for one, which files you have viewed, and the last result of the checks in each checkout, with the end of their output, are in the same database. The [contract](docs/mcp-contract.md#reviews-and-checks) says how long they stay there.

## Cross-harness messages (preview)

In **Settings → Session Messaging**, enable communication, then choose **Codex**, **Claude Code**, or **Grok** for automatic wake-up. An eligible session connects its inbox when it calls `register_work`. An existing session can register its work again. Other harnesses can use `open_inbox` for manual delivery. Waking a session can consume model quota. Turning off a harness switches its connected inboxes to manual delivery. Turning off communication disconnects all inboxes.

Use **Send test to session…** to test a registered recipient. Refresh sessions and receipts to see its acknowledgement. **File → Session Messages… → New Message…** lets you choose a connected session and send it a message. Refresh Session Messages to see acknowledgements and replies. A pull-only session receives your message when it next reads its inbox. A session with automatic delivery enabled gets the usual wake notice. The message is attributed to you and the separate automated notice identifies Logbook as its author.

Codex uses the local Homebrew CLI and its app-server daemon. Enabling Codex starts the daemon. If it has stopped, run `codex app-server daemon start`. An unattended recipient needs its normal Codex tool policy to permit `open_inbox`, `read_messages` and `acknowledge_message` in the resumed chat, and `read_review` and `answer_review_comment` when it takes part in reviews. Configure these specific tools for the trusted project or integration. A CLI override on the setup turn may be lost on resume. Receipt in the intended chat is the end-to-end check.

For a **standalone MCP server named `logbook`**, these are the narrow Codex permissions for idle chats. Put them in your Codex config, or in `.codex/config.toml` in a trusted project to limit their scope. The registration permission is only needed for unattended work registration, and the last two only for reviews.

```toml
[mcp_servers.logbook.tools.register_work]
approval_mode = "approve"
[mcp_servers.logbook.tools.open_inbox]
approval_mode = "approve"
[mcp_servers.logbook.tools.read_messages]
approval_mode = "approve"
[mcp_servers.logbook.tools.acknowledge_message]
approval_mode = "approve"
[mcp_servers.logbook.tools.read_review]
approval_mode = "approve"
[mcp_servers.logbook.tools.answer_review_comment]
approval_mode = "approve"
```

For a plugin-owned server, use Codex’s [plugin-scoped MCP tool policy](https://developers.openai.com/plugins/build/plugins) with the installed plugin ID and server name. Managed policy still applies.

Grok uses its native persistent monitor in a running session. When the Grok preference is enabled, the registration result asks Grok to start the bundled inbox monitor. Approve that monitor if Grok prompts. An idle session can then wake and acknowledge messages while Logbook is closed. If the monitor stops, register again or reopen the inbox to start it. For unattended receipts, allow the following tools in your Grok permission configuration; the last two are for reviews. Merge the entries into the existing allow list.

```toml
[permission]
allow = [
  "MCPTool(logbook__read_messages)",
  "MCPTool(logbook__acknowledge_message)",
  "MCPTool(logbook__read_review)",
  "MCPTool(logbook__answer_review_comment)",
]
```

Claude Code recipients can select `claude-channel` after repairing the bundled Claude integration and starting Claude Code with `--dangerously-load-development-channels plugin:logbook@logbook-app`. The bundled server advertises the channel capability; Claude still requires its own explicit startup consent for custom channels. Channels remain in research preview. For managed organizations, an administrator must set `channelsEnabled: true` in managed settings. When policy blocks channels, use `pull`. Existing sessions without that startup option use `pull` delivery once the updated MCP tools are available, reading their inbox at checkpoints. Registering MCP alone does not wake a session. See [Claude's channel reference](https://code.claude.com/docs/en/channels-reference).

See the [messaging contract](docs/mcp-contract.md#session-messaging-preview) for retention, cleanup and capacity policy. Deletion is not secure erasure or a promise that the database file immediately shrinks. The mailbox works while the app is closed through the shared MCP database.

## Build from source

Building requires macOS 14+, Swift 6, and Xcode 16 or later.

```sh
make build       # compile the app and MCP server
make test        # run the tests in parallel
make coverage    # run the tests in parallel and enforce coverage thresholds
make format      # format Swift sources
make lint        # check formatting and lint rules
make app         # assemble an ad-hoc signed Logbook.app
```

Launch the assembled app with:

```sh
open "Logbook.app"
```

The test suite covers the SQLite lifecycle and migrations, concurrent writers, model filtering and search, real Git repositories and worktrees, and MCP JSON-RPC subprocess behavior. Its isolated fixtures check legacy path preservation, bounded input staging and cleanup, and cancellation while subprocess readers finish. Coverage gates apply to the shared core, application model, and MCP server. Tests show most windows and settings off screen and use them through accessibility. A view without such a test is validated only by compiling and assembling the complete app bundle.

## Architecture

```text
Sources/LogbookCore/          shared models, the configuration file, Git discovery, and SQLite storage
Sources/Logbook/              testable SwiftUI views, models and integration logic
Sources/LogbookMCP/           testable stdio MCP request engine
Sources/LogbookLive/          production dependencies and composition
Sources/*Launcher/            app and MCP executable entry points
Sources/CSQLite/              system-library bridge to macOS SQLite
Integrations/                 bundled Codex, Claude Code and Grok Build plugins
Assets/AppIcon.icon/          layered Icon Composer source
Assets/AppIcon.png            rendered fallback for older toolchains
```

`LogbookCore` is independent of SwiftUI and MCP wire types. The launcher targets assemble production services through `LogbookLive`; the test target depends only on the core and testable consumer modules. The app reads repositories through `RepositoryReader`, and changes them only through `RepositoryWriter` and Clean Up. It edits the status of claims, while MCP servers own the session-registration workflow.

## Versioning

`SHORT_VERSION` in `scripts/common.sh` is the release version source. Bundle assembly writes it to `CFBundleShortVersionString` and to the version in each bundled integration's plugin manifest and the Claude Code marketplace entry, and the About window and bundled MCP server read the version from the assembled app bundle. Release notes are maintained in [CHANGELOG.md](CHANGELOG.md).

## Release

Pull requests to `main` run formatting, coverage, and app assembly in CI. Merge only when those checks pass and the branch is up to date with `main`, admins included; use merge or squash rather than rebase merging. Every push to `main` starts the release-only workflow. It rejects a version whose tag already exists; an untagged version can retry after a failed release. A version without an existing tag proceeds to a signed and notarized release artifact and GitHub release, then opens an update for the [Homebrew cask](https://github.com/MilosRandelovic/homebrew-session-logbook/blob/main/Casks/session-logbook.rb). Publishing requires the configured signing credentials; local builds remain ad-hoc signed. The cask is maintained in the sibling [`homebrew-session-logbook`](https://github.com/MilosRandelovic/homebrew-session-logbook) repository.

## License

MIT — see [LICENSE](LICENSE).
