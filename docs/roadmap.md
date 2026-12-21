# Roadmap

## Mail Rules Engine

Gmail-style filter & rule engine to automatically organize incoming or existing mail matching user-defined criteria (per-account or global).

- [ ] **Filter conditions:** reuse the existing search query grammar (`from:`, `to:`, `subject:`, keywords/phrases, `has:attachment`, `filename:`, `larger:`, account/folder scope, and exclusions) with live match preview before saving.
- [ ] **Automated actions:** apply local tags (message or conversation), move to a folder, archive, mark as read, star, or move to trash — respecting server-side safety/sync rules and avoiding duplicate execution on already-processed messages.
- [ ] **Execution & backfill:** run automatically on newly synced messages, plus an on-demand "Run on existing mail" pass with dry-run preview and activity log.
- [ ] **Sync & management UI:** enable/disable, reorder, edit, and sync rules encrypted across devices via vault state sync.

## MCP Token Efficiency

Investigate ways to reduce token consumption for invoking agents by making MCP tool return payloads more compact and selective without losing needed context.

- [ ] **Audit tool response payloads:** measure token usage across `search_messages`, `list_messages`, `get_message`, `get_thread`, `list_folders`, and `list_accounts` (repeated fields, verbose keys, HTML/boilerplate bloat, quoted reply chains, redundant account metadata).
- [ ] **Compact & field-selectable responses:** evaluate concise response formats, optional `fields` / `format` parameters (e.g. `compact` vs `full`), smarter body/quote trimming, and deduplicating repeated thread/account headers.

## Gmail OAuth

Try connecting a Gmail mailbox with Google OAuth instead of an IMAP app password. Current scopes are `gmail.modify` and `gmail.send`.

- [ ] **Per-account profile & metadata display (after OAuth setup):**
  - Request `https://www.googleapis.com/auth/userinfo.profile` alongside `userinfo.email` on Google OAuth sign-in.
  - Fetch and display per-account profile info in the sidebar and `AccountDetailView`:
    - Profile picture / avatar (`userinfo.picture` on Google, `/me/photo/$value` on Microsoft Graph)
    - Full name & given/family name (`userinfo.name`, plus `users/me/settings/sendAs` `displayName`)
    - Send-as aliases and signature (`users/me/settings/sendAs`)
    - Total account message & thread counts (`users/me/profile`) and Workspace domain (`hd`)
    - Fallback for IMAP-only accounts: infer display name from `[Gmail]/Sent Mail` `From:` or `INBOX` `To:` headers.

## Mailbox Export

Per-mailbox export in Mailbox Settings, written to a folder the user picks. Exports are unencrypted (unlike the vault), so the UI should say so. App-only, not an MCP tool. Format not decided yet; options and trade-offs below.

- [x] **Export stored mail** (local only, with optional Sync & Export): deduplicated once per message with `X-Gmail-Labels` / `X-MailMCP-Folders` headers; user-selectable `.eml` folder, `mbox`, `JSON Lines + summary`, and static `HTML` archive; excludes local tags and kept copies of removed mail.
- [ ] **Export all data** (from the server, lossless, attachments included): original RFC 822 messages for whatever isn't stored completely, streamed straight to the chosen folder.
  - IMAP already fetches raw messages; Gmail API needs `format=raw`; Microsoft Graph uses `/messages/{id}/$value`.
  - Gmail labels: export All Mail once (plus Spam and Trash) with an `X-Gmail-Labels` header like Google Takeout, or one file per label (duplicates messages with several labels).
  - Large mailboxes can hit Gmail's 2.5 GB/day download limit (background sync caps at 1,500 MB/day): decide whether export respects the cap, ignores it, and/or is resumable.
- [x] **Packaging:** unencrypted `.zip` archive or plain folder (defaulting destination to `~/Downloads`).

### Format options

Full export (original messages):

- **mbox, one file per folder.** Pros: standard archive format (Google Takeout), imports into Apple Mail (File › Import Mailboxes…) and Thunderbird, few files, lossless. Cons: not browsable in Finder (Quick Look shows raw text), multi-GB single files, slightly incompatible variants, Gmail can't import it.
- **Folder of .eml files** (`Inbox/2026/2026-10-23 Sender – Subject.eml`). Pros: double-click opens in Apple Mail without importing, Quick Look renders it with attachments, Spotlight indexes the contents, lossless. Cons: tens of thousands of small files (slow in Finder, slow to copy), Gmail messages with several labels need duplicates or store-once.
- **Maildir.** Lossless but meant for mutt/Dovecot; not useful on a Mac.

Metadata export (snapshot alongside the messages):

- **JSON Lines + summary file.** Pros: easy for scripts and agents, every field kept, streamable, diff-friendly. Cons: not readable by people. Open with a text editor or `jq`.
- **SQLite.** Pros: exact copy of the cache tables, queryable, one compact file. Cons: needs an app (DB Browser for SQLite, TablePlus) or `sqlite3`; schema is internal and may change.
- **CSV (headers only, bodies as separate files).** Pros: opens in Numbers/Excel, sortable, Quick Look preview. Cons: bodies don't fit in cells (Excel cuts them at ~32k characters), encoding issues in Excel.
- **HTML archive** (listing page plus one page per message). Pros: friendliest to read in any browser, portable. Cons: read-only, can't be re-imported, large mailboxes need paging, remote images must stay blocked.

Current leaning: messages as an .eml folder (copied from the store) with optional mbox; metadata as JSON Lines plus an HTML archive.


## Automated UI Testing (bug discovery)

Random "monkey" testing to discover crashes, hangs and broken state, plus faster model-level random tests. Build in this order:

- [ ] **UI test mode** (launch flag, e.g. `--ui-testing`): throwaway vault with fake accounts, a mock mail provider serving a few hundred synthetic messages (HTML, attachments, long subjects, odd charsets), a separate cache directory, and no network. The monkey must never touch real mailboxes.
- [ ] **Model-level random tests** in `MailMCPTests`: random sequences of select, archive, trash, move, refresh, background-sync cache change, load more and search against `MailboxReaderModel`. After each step check invariants: no duplicate rows, list sorted newest first, the selection still exists, held-back new mail never also in the list. Seeded, runs on every build.
- [ ] **UI monkey** (new XCUITest target and its own scheme, run on demand): a seeded random walk over visible controls (click, type, shortcuts like ⌘R ⌘⌫ ⌘, Escape, column drags, window resizes). After each step assert the app is running, responsive within a few seconds, and shows no unexpected error alert. On failure save a screenshot, the action log and the seed (rerun with the same seed to replay), and collect new crash reports from `~/Library/Logs/DiagnosticReports`.
- [ ] **Sanitizer runs** for the monkey scheme: Thread Sanitizer, Main Thread Checker, Address Sanitizer, plus scanning the console for SwiftUI runtime warnings.

Catches: crashes like the Free up space slider trap, layout-loop crashes from resizing and column drags, threading bugs. Doesn't catch: visual-only problems (review saved screenshots) or real-server behavior (Gmail rate limits, unusual IMAP responses).

## IMAP Connection Reuse

Every IMAP operation (opening an uncached message, listing a folder, marking read, archiving) currently opens a new connection, logs in, selects the folder and disconnects. That costs several network round trips per click, which is most of the remaining delay when a message isn't cached yet.

- [ ] Keep one logged-in connection per account, reused across operations and serialized so commands don't interleave.
- [ ] Remember the selected folder and skip `SELECT` when it hasn't changed.
- [ ] Close idle connections after a minute or two, and reconnect transparently when the server drops one (timeouts, sleep / wake, network change).
- [ ] A separate connection for background sync so a long sync never queues the reader's fetches behind it.
- [ ] Measure before / after: time from click to message shown for an uncached message.

## Several agents at once

The socket accepts many agents, and each agent can have many tool calls in flight. They all land on one app, and that app treats them like one user.

- Every tool runs through `MailMCPTools.call` on the main actor, the same actor as the window. Network waits leave it, but account lookup, building a provider, encoding the result, and writing tool history all queue there. Two busy agents hitch the UI and each other.
- `provider(for:)` builds a new Gmail or Graph client per call, each with its own copy of the OAuth tokens. When the access token is expired, every in-flight call refreshes and writes the vault. A provider that rotates the refresh token invalidates the other refresh.
- IMAP holds one lock per account for the whole connect, login, command, and disconnect (`IMAPAccountGate`). The reader, background sync, and every agent wait on it. Each waiter still opens a new connection, so a burst logs in over and over and can hit Gmail's simultaneous-connection cap. A long search blocks a short `get_message` from the other agent. Connection reuse (above) is part of this; it is not enough on its own.
- Agent reads are local only, but `sync_accounts`, `get_message` on an unstored body, and every write still reach the server. Cache writes share one SQLite writer.
- Nothing limits how many server calls are in flight. Two agents each firing parallel writes or syncs means unbounded IMAP logins and Gmail requests until the server starts failing them.
- File, trash, and send from two agents on the same mailbox are not ordered.

- [x] **Move tool work off the main actor.** Keep vault and UI updates on the main actor. Run search, fetch, and file off the main actor with isolated SQLite reader lanes and coalesced MCP activity updates so busy agents do not stall the window or each other.
- [ ] **One mail client per account**, shared by the reader, sync, and every agent. One token refresh at a time; other callers wait for that result instead of refreshing again.
- [ ] **Lanes per account.** A short server call (`get_message` on an unstored body) is not stuck behind a body sync or another agent's filing. Cap in-flight server calls per account (IMAP connections and Gmail requests) and queue the rest. The reader and a single-message read go first.
- [ ] **Say when an account is busy.** A tool that is waiting returns quickly with a clear "account busy, retry" or waits with a bounded timeout, instead of hanging until the server drops the connection. Tool history keeps which agent was waiting.
- [ ] **Order writes per account** so two agents filing or trashing the same mailbox cannot interleave a move with a read of that message. The second write sees the first write's result.

## SMTP EHLO hostname

SwiftMail's SMTP client sends `EHLO` with `ProcessInfo.processInfo.hostName`. Resolving that name does an mDNS lookup, so the first send triggers macOS's "Allow MailMCP to find devices on local networks" prompt. The Mac's name (often the owner's real name) also ends up in the `Received:` header of every sent message. Denying the prompt doesn't stop sending.

- [ ] Send a fixed EHLO name (`localhost` or a neutral constant) instead of the host name. SwiftMail is pinned to a remote revision in `project.yml`, so either vendor a patched local copy (no upload) or fork it on GitHub (pushes code; ask first).
- [ ] Check that Gmail and Outlook SMTP accept the fixed name, and that the Local Network prompt no longer appears on a fresh install.

## Attachments

Attachments live inside each message's stored `.eml` (with the Everything sync option, or once a message is opened). The reader previews them with Quick Look and `get_attachment` extracts them locally; `has:attachment` and `filename:` search the stored attachment lists.

- [ ] **Attachments browser:** one list across mailboxes (filename, type, size, sender, date, which message). Open the message, preview, or save. Search by filename. This is the "one place" view; the icons in the reader stay.
- [ ] **OCR for agent search.** `search_messages` only matches the FTS index of subject and body. Text inside attachments is invisible, including scans, photos of receipts, and PDF pages that are images. For attachments already in a stored `.eml`, extract text locally with Vision (no upload) from images and from PDF pages that have no text layer. PDFs and office files that already have a text layer are extracted without OCR. Store that text next to the message and add it to `messages_fts`, tagged with the filename, so an agent search hits it the same way it hits a body. Re-run only when the message's `.eml` changes. The extracted text goes with the message when it is removed. It is not a separate thing agents have to request.

## Cross-platform CLI (headless Linux / Unix + macOS side-by-side)

A headless `mailmcp` CLI that runs without a GUI across Unix/Linux environments (remote devboxes, Linux desktops, SSH sessions, containers) while also working side by side with `MailMCP.app` on macOS without splitting the vault, cache, OAuth token refresh, or `mcp.sock`.

### Open decisions

- **Implementation language / target matrix:**
  - *Cross-platform Swift (`MailMCPCore` SwiftPM package + static Linux SDK)* — reuses `VaultFile`, `VaultMerge`, `MailboxCacheStore`, providers, `RFC822`, and `MailMCPTools`, with `MailMCP.app` consuming the same package. Best if Linux (`x86_64`/`arm64`) + macOS are the primary targets; weak on BSDs.
  - *Go or Rust CLI* — runs on virtually every Unix/Linux variant (glibc/musl, FreeBSD, OpenBSD, RISC-V) with tiny static binaries, but requires re-implementing or migrating the mail engine and keeping vault/SQLite/socket formats in sync.
- **macOS side-by-side ownership:**
  - *Shared daemon (`mailmcpd` / `mailmcp daemon`)* — one headless daemon owns the unlocked vault, SQLite writer, sync scheduler, and Unix socket; both the CLI and `MailMCP.app` act as thin clients.
  - *Host-or-client handoff* — `MailMCP.app` stays self-contained; CLI proxies to the app's socket when running and runs standalone/headless when it isn't.

### Work items

- [ ] **Extract UI-free `MailMCPCore` engine:** decouple vault, cache, sync, providers, and `MailMCPTools` from `@MainActor` `AppState`, `AppKit`, and `SwiftUI` (overlaps with *Several agents at once* above).
- [ ] **Replace Apple-only dependencies in core:**
  - `VaultCrypto` / `FileHash` (`CommonCrypto`, `CryptoKit`, `SecRandomCopyBytes`) → `swift-crypto`.
  - `TLSSocket` (`Security` SecureTransport, used by legacy `IMAPClient` Gmail raw search and `SMTPClient`) → NIOSSL / `SwiftMail`.
  - `OAuthClient` (`NSWorkspace`, `NWListener`, custom `mailmcp://` scheme) → portable loopback server + `xdg-open` / URL print + headless paste-callback or Device Code flow for SSH.
  - `MCPStdioServer` / `MCPCallLog` (`Darwin`, `SO_NOSIGPIPE`, `LOCAL_PEERPID`, `proc_pidpath`) → POSIX/Linux equivalents (`MSG_NOSIGNAL`, `SO_PEERCRED`, `/proc/<pid>`).
  - `VaultSyncWatcher` (`O_EVTONLY` / `DispatchSource`) → `inotify` or lightweight polling on Linux.
  - `KeychainWrap` (`Security` / `LocalAuthentication`) & `PowerState` (`IOKit.ps`) → behind platform protocols (macOS Keychain / IOKit vs. passphrase-only or `libsecret` / `/sys/class/power_supply` on Linux).
  - `Paths` → keep `~/Library/Application Support/MailMCP` on macOS (shared with the app) and XDG paths (`~/.config/mailmcp`, `~/.local/share/mailmcp`, `$XDG_RUNTIME_DIR/mailmcp.sock`) on Linux/Unix.
- [ ] **Daemon & socket protocol:** single socket owner holding unlocked keys in memory (with optional idle auto-lock), serving both MCP JSON-RPC (`mailmcp mcp` stdio proxy) and CLI/app control commands.
- [ ] **Headless CLI commands:** `daemon`, `mcp`, `unlock`/`lock`/`status`, `vault` (create, sync, interactive merge), `account` (add, list, remove, probe), `search`/`read`/`thread`/`folders`/`sync`, `pending` (list, show, approve, reject, plus optional notify hook), `tools`/`config`, and `install` for agent configs.
- [ ] **Headless MCP instructions:** omit or adapt `mailmcp://message?…` instructions when no macOS GUI app is attached.

## Less Imminent

### UI Polish (from the October UI review)

- [ ] **Responsive Tool History dashboard:** at narrow widths "Calls by Tool" and its description wrap into single letters beside the By Tool / By Mailbox picker, and By Mailbox's fixed label widths push charts and agent stats past the window edge. Stack the header above the picker and let the side column move below the breakdown when narrow.
- [ ] **OAuth setup help:** step-by-step instructions for creating the Google client ID / secret (and Microsoft), plus a saved / not saved indicator on the OAuth fields.
- [ ] **Effective permissions summary:** one line under the safety preset listing what agents can actually do once individual MCP tool switches are applied (for example "Agents can read, draft and file; sending is off").
- [ ] **Failure reasons in tool history:** failed calls show their arguments but not why they failed. Check whether the call log keeps the error text; store it if not, and show it on the failed entry.
- [ ] **Account filter in the sidebar:** a filter field above the mailbox list (match name or address) for vaults with many accounts.

### Mail vault (cache across devices)

The credential vault already mirrors one encrypted file into a folder the user picks (iCloud Drive, Dropbox, or anything else). If only one side changed it pushes or pulls; if both changed, Settings › Vault opens a merge preview. That file is accounts, tokens, and settings. It is not the mail cache.

Stored mail is a SQLite index plus a folder of `.eml` files, together many gigabytes, and those folder-sync services are not a database. They upload partial files, invent "conflicted copy" duplicates, and report a file as missing while it is still transferring. Putting `mail-index.sqlite` in that folder will corrupt it. Do not sync the live store.

Sync a replica of cached messages beside the credential vault, in a second folder (or a subdirectory of the same one). The mail server stays the source of truth. The vault is only so a second Mac can fill its cache without re-downloading. A later mailbox sync corrects anything the vault got wrong.

- [ ] **Per-message files, not one database.** The stored `.eml` files are already one per message; copy them, content-hashed, plus a small manifest per account with ids, hashes, flags, folders and labels. Messages stored with attachments are large, so "include attachments" is its own switch, off by default.
- [ ] **Conflict rules for an unreliable folder:**
  - A file that is missing, truncated, or fails its hash is skipped and retried. Absence is never a delete.
  - A new id on either side is a union. No prompt.
  - Bodies are immutable. Same hash means the same message. A hash mismatch keeps the local copy and records the other hash for the next server sync to settle.
  - Flags, folder, and labels merge per field: newest `updated_at` wins, with a device id so equal timestamps do not bounce.
  - Deletes are tombstone records. A tombstone loses to a newer copy of the same message. The next server sync resurrects a message that still exists on the server and drops one that does not.
- [ ] **No merge dialog for mail.** The credential vault still asks, because it holds secrets and a wrong choice locks the user out. Mail is a cache of the server, so the rules above run unattended. Surface a one-line "imported N, skipped N unreadable" in Settings, not a per-message picker.
- [ ] **When it runs:** after a mailbox sync finishes, and on launch once the vault is unlocked. Manual "Sync mail vault now" next to the existing vault sync. Pause while a mailbox sync is writing the same messages.
- [ ] **Encryption:** same passphrase as the credential vault, so a cloud folder does not hold readable mail. Decrypt only into the local cache.

