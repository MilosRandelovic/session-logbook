# MCP contract

Logbook defines the local stdio MCP contract consumed by coding harnesses, the bundled activity hooks and agent workflows that claim, heartbeat and complete work through its tools. This document is the canonical consumer-facing contract; [AGENTS.md](../AGENTS.md) owns internal implementation and safety invariants, and [README.md](../README.md) owns installation and user guidance.

## Transport and schema

Launch the bundled `logbook-mcp` executable through the harness's MCP configuration. Each launch has its own stdio connection and shares the durable local database with the app and other MCP subprocesses. The app need not be running; connection lifetime is controlled by the caller and is not a universal process-per-conversation guarantee.

Stdout contains JSON-RPC responses and the declared channel notifications; diagnostics go to stderr. `tools/list` publishes the argument schema, required fields and allowed enum values. Unknown arguments and incorrectly typed values are rejected rather than ignored. Tool errors have `isError: true` and an error payload; they do not acknowledge a successful mutation.

Requests are UTF-8 JSON records separated by ASCII LF. Complete records are processed while stdin remains open, without waiting for a full read chunk or EOF. Each record is limited to one mebibyte before parsing, including whitespace. An oversized record receives one `-32600` error; the server discards its remainder through LF and resumes with the next record. Malformed UTF-8 receives `-32700`. A nonempty final record is processed at EOF even without a trailing LF.

Successful tools return object-shaped `structuredContent` plus text containing the same JSON payload after a human-readable summary. Consumers should read the structured payload rather than parse the summary. Optional absent item fields may be omitted from JSON. Item timestamps are ISO 8601 strings, and `id` is the durable work-entry identifier used by mutations.

## Ownership and mutations

| Tool | Consumer-visible result |
| --- | --- |
| `register_work` | Acknowledges the committed claim for a session, repository and branch; repeating that identity refreshes the existing eligible claim instead of creating another |
| `update_work` | Acknowledges committed status, summary, theme or PR metadata changes and refreshes the deliberate heartbeat |
| `heartbeat` | Acknowledges a deliberate renewal of responsibility for the identified entry |
| `observe_activity` | Returns `count` and `entries` for matched committed activity updates; an empty list is a successful no-match, not proof that the session is idle |
| `handoff_work` | Acknowledges committed ownership transfer to `toSessionId` and `harness` |
| `complete_work` | Acknowledges explicit completion, or abandonment when `abandoned` is true |
| `list_work` | Returns a reconciled read and scan completeness, not a mutation acknowledgement |

Item-mutating tools do not run a workspace scan before acknowledging the committed item. Their payloads contain durable fields, not read-only inferred activity. A successful mutation therefore does not prove that discovery is complete or that its activity badges equal a later reconciled read.

Pass the actual harness and stable session ID when registering ownership. Grok uses `grok` (the `grok-build` alias is accepted for activity matching). On a Grok connection, legacy Claude harness names supplied by compatible registration/activity hooks are normalized to `grok`; handoffs remain explicit. Grok session environment identity takes precedence over inherited Claude/Codex session variables; the bundled Grok MCP configuration marks its harness explicitly when no session environment is available. If omitted, registration uses available harness session environment information, observed session information or a generated connection-local fallback. Opaque stored session IDs and Git branches are compared by UTF-8 bytes, not canonical Unicode equivalence. Branch registration removes leading and trailing ASCII space, tab, CR and LF padding but preserves other branch bytes, including Unicode line separators. A repository is identified by its stored path. An existing path inside a workspace that may be read, meaning one whose root was found on this Mac when the configuration was loaded, is stored as its real path, as long as that is inside the workspace too. This includes a path written through a configured root that is a symlink, while the link still leads to the folder it led to when Logbook first loaded it. Every other path is kept as written, after lexical normalization.

Supply `sessionTitle` on `register_work` or `update_work` with the harness’s chat title. When the harness does not expose one, first register without a title and inspect the returned `sessionTitle`. For Claude/Grok, if absent, call `list_work` filtered by the returned `sessionId` and inspect the row whose `id` matches the registration. This reconciled read can discover Claude and Grok titles that scan-free registration cannot return. Only if that row also has no title, supply a short descriptive fallback with `update_work`. A supplied title is a single line of at most 512 UTF-8 bytes after trimming. Omission preserves the current title. The title is shared across claims for the same harness and session ID. Title metadata changes presentation and search only; `register_work` and `update_work` still renew the affected claim’s deliberate heartbeat. Existing clients can omit it. Codex claims without a supplied title can display the matching local Codex index title.

Registration requires an absolute, NUL-free repository path. Omitting `worktreePath` preserves an existing worktree; an explicit empty string clears it. A nonempty `worktreePath` must be absolute and NUL-free; JSON null is invalid. Registration may retain a path outside the configured workspaces as inert metadata; a claim does not authorize filesystem access. Workspaces are defined in the user's configuration file. Malformed-path legacy claims remain readable but cannot acquire inferred or hook activity.

Omitting registration metadata preserves existing values where the published schema says so. For registration, an explicitly empty theme resets it to `Unsorted`. Clearing or changing a PR URL clears its previous PR state unless a new state is supplied; an explicit PR state requires an effective nonempty PR URL. MCP PR and check information comes from the owning session. The desktop app separately queries GitHub during [reviewed claim completion](../README.md#reviewing-claims-that-are-ready-to-close), an explicit app action outside MCP. Review suggestions are transient; user-confirmed completion persists completed status and merged PR state for subsequent MCP reads without renewing heartbeat or activity.

Heartbeats are leases, not process-liveness evidence. Completion and abandonment are explicit; neither stale activity nor a missing transcript implies completion.

## Reconciled reads

`list_work` returns `count`, `entries`, `scanComplete` and `scanDiagnostics`. It includes open statuses by default; `includeClosed` admits historical entries, while an explicit `status` selects that status. Optional repository, session and theme predicates further restrict entries. The session predicate compares the exact stored UTF-8 identity.

Claims and the workspaces they are checked against are loaded from one SQLite read-transaction snapshot. Local scans run after that transaction is released. Git and transcript observations can change during scanning; this is not an atomic multi-repository snapshot.

Workspaces and repositories come from the configuration file, which the server reads again for every call. `scanComplete` is false when discovery has an omission diagnostic, including when no workspaces are configured and discovery has not run, and when the file could not be loaded and earlier workspaces are in use. An absent or unavailable workspace root keeps it false on every call until the folder is there, so retrying does not clear it. A complete scan covers the listed repositories that exist on this Mac; a repository that is unlisted or absent is neither scanned nor reported, so its claims are returned without inferred Git activity. A call that asks for an unlisted one with `repositoryPath` says so in `scanDiagnostics` and is never complete, because work that nobody claimed there can't be seen. Entries may still be returned. Consumers must treat scan-dependent activity and absence as provisional, inspect `scanDiagnostics`, and retry when appropriate; a successful tool response alone does not certify complete discovery.

The app distinguishes inventory omissions (Scan incomplete) from unavailable activity evidence (Activity limited). Both remain incomplete on this wire contract; diagnostic categories and display grouping do not change its fields. Ordinary Git deletions retain dirty state without a timestamp and are not omissions merely because their deleted file is absent.

If a workspace is added or removed during scanning, or its folder, the symlink it was configured with, whether it may be read, or its list of repositories changes, the server returns a fresh committed claim snapshot without inferred activity, with an incomplete/retry diagnostic. It does not merge activity proved before the change.

## Activity and attention

Deliberate `heartbeatAt`, durable hook `harnessActivityAt` and read-only inferred `observedActivityAt` are separate. Hook and inferred activity never renew the ownership lease. Stored rows and mutation acknowledgements have no inferred projection; reconciled reads may include one.

Stale means an open entry's latest activity is more than two days old. Drifted means recent observed or hook activity is newer than its deliberate heartbeat and that heartbeat is more than one hour old; stale takes precedence. Closed entries do not become stale or drifted. The app and MCP evaluate these states through the shared core rules.

`observe_activity` requires the current Git checkout and branch inside a workspace that may be read and one unambiguous eligible open claim for the harness, effective working path and branch. An explicit session identity wins only when uniquely matched. Unknown-session adoption is limited to the generated connection-local fallback claim and cannot bypass competing ownership. Detached, non-Git and ambiguous paths, and paths outside every workspace that may be read, leave claims unchanged.

Transcript fallback verifies historical checkout identity and chronology separately from current-checkout hook writes. Its bounded fixed stores and privacy boundary are described in [Local data](../README.md#local-data). Inferred activity is not proof of a live process, and a no-match or incomplete scan is not proof that no work occurred.

## Repositories and worktrees

| Tool | Consumer-visible result |
| --- | --- |
| `list_repositories` | Returns `count`, `repositories`, `scanComplete` and `scanDiagnostics`; `repositoryPath` keeps only the repository at that path or with a worktree there |
| `create_worktree` | Acknowledges a new worktree with its `worktreePath`, and says in `createdBranch` whether the branch is new too |

`list_repositories` has the repositories of the configuration file and what the user decided for each: `protectedBranches`, `worktreeFolder` for new worktrees, `checks` that only the user runs, and `remote`, the address the file names for it, without a user name or password for a web server. The clone's own address can differ, and `remote` is missing when the file names none. All four are missing while that file can't be loaded: they are unknown then, and not the defaults.

Every checkout comes with its `branch`, the number of its uncommitted files in `changedFiles` and of those in conflict in `conflictedFiles`, and the open claims on it, whose `stale` is the one of `list_work`. `ahead` and `behind` compare the branch with its `upstream`. They are missing when `upstreamGone` says that the remote no longer has it, because its commits can then be nowhere else. `aheadOfDefault` counts the commits that the default branch lacks, for a branch without an upstream of its own. A branch that follows one of another name, as one made from `origin/main` does, has none of its own, and comes without `upstream`. `merged` is true for a branch that had commits or an upstream of its own and of which the default branch has every commit. `state` is `read`, `absent` or `unreadable` for a repository, and `read`, `outside-workspaces` or `unreachable` for a checkout; nothing else is known about those that were not read. `scanComplete` means the same as in `list_work`.

`create_worktree` is the only tool that changes a repository. It accepts a repository of the configuration file by the path of its main checkout, and refuses while that file can't be loaded, because the folder comes from there. The folder gets the last part of the branch's name, or all of it with dashes when another worktree has that name. An existing local branch is checked out as it is. One that is only on a remote starts where it was there when it was last fetched, and follows it, and `startingFrom` can't name another branch for it. Any other starts from `startingFrom`, or from the default branch as it is on this Mac, or as it was last fetched when it is not here or only lacks commits. `startedFrom` says which it was. Nothing is fetched and nothing is claimed, so a client calls `register_work` afterwards. Git runs with the user's own configuration and hooks.

## Reviews and checks

A review is what the user writes about a branch in the app, and checks are commands that the configuration file lists for a repository. Neither is the review or the checks of a pull request, whose state a claim has in `checkStatus`.

| Tool | Consumer-visible result |
| --- | --- |
| `request_review` | Acknowledges that the app shows the request beside the claim, with an optional `note` of what to look at; asking again opens it again |
| `read_review` | Returns the request and every comment that was sent, in the order of files and lines |
| `answer_review_comment` | Acknowledges an answer, with the `commit` that solves the comment when there is one; `text` is required unless `solved` is true, and another answer replaces this one |
| `read_checks` | Returns how the configured checks went that the user ran last in a checkout, with the end of their output |

A review belongs to a repository and a branch, and is about the commits that the default branch does not have. Comments stay with the user until they send them. The session that the claim belongs to then finds them in `read_review`, and so does a later claim on the same repository and branch. When that session's inbox is open, one message with the comments arrives there too; a long review is cut in the message, never in `read_review`. A review without comments sends a message that says so. The app shows a request for as long as its claim is open, and a request whose claim has ended can't be answered any more, so a session keeps its claim open while it waits. The user can only answer one in a repository of the configuration file. `reviewedAt` is the time at which the user finished a request.

Changing a review needs an open claim. `note` and `text` have room for 4 KiB each, and `commit` is a hash of 7 to 64 hexadecimal digits; anything else is refused. `line` counts in the new version of the file, or in the old one when `isRemovedLine` is true, and both are as they were when the comment was written; `code` is what the line said. Comments, requests, files the user has viewed and results of checks are removed 90 days after they last changed.

`read_checks` has `head`, the commit that was checked out, and `changedFiles`, how many files had uncommitted changes, both read when the checks started, so that a client can tell whether the result is about what it has now. The `state` of a check is `passed`, `failed`, `stopped` when the user ended it, or `unfinished`. A check can stay `unfinished` when the app was quit while it ran, until the user looks at the checks of that checkout again. It is `stopped` from then on. `exitCode` is there when the command ended by itself. `isOutputCut` is true when `output` is only the end of what it printed. `problem` says why a check failed without an exit code, which includes one that went on for longer than an hour. Agents can't run the checks with this server.

## Consumers

The bundled Codex and Claude Code hooks call `observe_activity`; the Grok command hook calls the same store activity operation through `logbook-mcp --observe-grok`, without using MCP stdout. Their optional `event` is accepted but not persisted. Agent workflows outside this repository consume claims, ownership reads, heartbeats, status updates and completion. Consumers use this contract without gaining permission to broaden workspace traversal or mutate harness configuration.

## Session messaging preview

Messaging is disabled until the user enables it in the app's Session Messages window. These tools do not run discovery. Addresses combine the literal UTF-8 harness and actual session ID; generated connection IDs are rejected. `open_inbox` requires the session ID and harness to match the named open work claim and any session ID supplied by the server environment. A connection cannot subsequently bind another identity. Without a harness-provided ID, the caller attests its identity; all clients run under the same trusted local-user boundary as work registration. This is not sender authentication against a malicious local client.

| Tool | Arguments | Effect |
| --- | --- | --- |
| `open_inbox` | `workId`, `sessionId`, `harness`, optional `delivery` | Register this session's contact using an open claim; omitted delivery uses the enabled harness preference and available adapter, otherwise `pull` |
| `list_contacts` | none | Return an object with `contacts` and `count`; each opted-in contact includes its work ID, address, optional sessionTitle, summary, theme and delivery mode |
| `send_message` | `toWorkId`, `text`, `requestId`, optional `replyTo` | Persist a direct message; a reply must reference an unresolved message addressed to this sender by the target |
| `read_messages` | optional `afterMessageId` | Return a page of retained incoming and outgoing messages with `nextAfterMessageId`; an expired or cleared cursor requires restarting pagination |
| `acknowledge_message` | `messageId` | Recipient records receipt; does not claim completion |
| `resolve_conversation` | `messageId` | Either participant closes the whole exchange and starts its shorter retention window |

Desktop-authored messages use the reserved sender `{"harness":"logbook","sessionID":"mcp-user"}`. The desktop user can send to any connected session, including pull-only contacts. Sessions read and acknowledge these messages normally. To reply to the desktop, call `send_message` with the original `id` as `replyTo` and its `workID` as `toWorkId`. The reply appears in the Session Messages window and shares the conversation deadline. Automated wake notices never contain the user’s message text. Read the stored message for its sender and contents.

A contact represents one current work claim per session; opening another claim for that session replaces its contact. Closed or handed-off claims no longer route through the former contact. Contacts expire after seven days without opening or reading the inbox. Disabling messaging deletes contacts, retaining messages until cleanup or explicit clearing.

Messages carry `id`, `conversationID`, `requestID`, `sender`, `recipient`, `workID` (the target claim), `text`, optional `replyTo`, `createdAt`, `expiresAt`, optional `acknowledgedAt`, optional `resolvedAt`, and `deliveryState`. MCP dates use ISO 8601. Reading does not acknowledge. The request ID deduplicates retries for the sender while the message is retained, and conflicting reuse is rejected; expiry or clearing ends that deduplication window. Conversation replies share the original deadline. Resolved conversations reject further replies.

The limits are 16 KiB of UTF-8 text per message, 128 UTF-8 bytes per request ID, 100 retained incoming messages per recipient, 1,000 retained messages globally, 200 contacts, and 32 messages per conversation. Inbox pages contain at most 20 messages in insertion order. At capacity, sending fails explicitly; unread messages are not silently evicted. Every conversation expires seven days after its first message, even if unread; resolution removes it after 24 hours or its original deadline, whichever is sooner. Cleanup runs on mailbox access and app refresh, with no background process required while every client is closed. The SQLite file may retain reusable free pages.

Delivery states distinguish `queued`, `attempted`, `notified` (Claude notification or Grok monitor notice emitted), `queue-accepted` (Codex CLI accepted), `unavailable` (queue returned failure or no executable was found), and `uncertain` (the Codex queue call threw or timed out). A Grok monitor output failure can retain `attempted` and is never automatically replayed. The server commits `attempted` before notifying and never automatically replays an attempt, including one interrupted by a crash. These states do not mean the recipient read or acted on the message; only `acknowledgedAt` records receipt. Pull access remains available after failed delivery. Each wake notice identifies Logbook as its automated author before giving inbox instructions, even when the harness displays it as a user turn. It carries the message ID. The recipient reads the sender and body through MCP under its existing permissions. Sessions should acknowledge requests once, reply only when useful, and resolve completed exchanges rather than replying to acknowledgements.

Settings stores automatic registration per harness in the shared database. After a successful `register_work`, the MCP connection binds a matching, stable Codex, Claude Code or Grok identity when the user enabled that harness and global messaging. A missing adapter selects pull. The registration summary reports the resulting delivery or inbox error; a mailbox failure does not invalidate a committed work claim. Clients reconnecting to their existing claim can call `open_inbox` without a delivery override. Before a harness preference is set, explicit Claude and Codex delivery remains available for compatibility. Switching a harness off atomically downgrades existing push contacts and rejects explicit push. Global disable revokes contacts. The app can send a bounded wake test from a reserved application identity; only the recipient can acknowledge it, which also resolves that test.

Claude delivery requires the server's `--channel` option and Claude Code's custom-channel startup consent. The bundled Claude integration supplies the server option; the [README](../README.md#cross-harness-messages-preview) describes harness startup and managed-policy requirements. Channel notifications are polled while the server is idle. Codex delivery invokes a local Homebrew CLI with `queue --thread <UUID> --message <notice> --resume`, using a bounded subprocess; it does not launch a second interactive client or assert that a closed desktop session woke. Automatic delivery is an adapter capability, not a guarantee of MCP itself.

Grok uses `grok-monitor` with a stable Grok session UUID, the Grok adapter and explicit consent in Settings. The registration or inbox result supplies a command for the native persistent monitor. Grok owns the monitor process and applies its tool permissions. This delivery value records the selected adapter. The monitor must be running to wake an idle turn. It emits a notice with message and work IDs for each claimed message, leaves acknowledgement to the recipient, and exits when its contact expires, closes or switches to manual delivery. Starting another monitor for the same session does not replay claimed attempts. Reopen the inbox or register again after reconnecting.
