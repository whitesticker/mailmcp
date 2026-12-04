# Sync and retention strategy

This is the source of truth for how MailMCP caches mail locally and how long it keeps it. Strategies are expected to change; when one does, update the sections below and add an entry to the experiment log at the bottom.

**Current strategy:** v3 (December 3, 2026)

## Principles

- **One cache for everyone.** Mail you open in the reader and mail an agent searches or reads go through the same cache. There is no separate "agent" or "user" access path.
- **A mirror, not a window.** Every mailbox mirrors its whole account (every folder) at the level its sync option asks for, and follows the server: messages deleted or moved there are removed or re-filed here.
- **Mail is kept as `.eml`.** Each message is one standard RFC 822 file. The SQLite database only indexes it (listing rows, search index, attachment sizes).
- **Opened mail stays complete.** A message you or an agent opens is downloaded whole and kept whatever the sync option.
- **Nothing is deleted to save space.** There is no size limit. Settings › Storage shows how much is used and what takes the space; you lower a mailbox's sync option or clear storage yourself.

## Sync options

Each mailbox has exactly one of three options, chosen when you add it and editable later in Settings › Storage, Settings › Sync, or its Mailbox Settings.

| Option | Each message's `.eml` holds | Typical size |
| --- | --- | --- |
| Headers only (default) | The original header block | ~2–4 KB |
| Everything except attachments | Original headers, decoded text and HTML parts, a placeholder per attachment (name, type, size) | ~10–40 KB |
| Everything | The message exactly as the server holds it | the message size |

- **Default:** Headers only, every 30 minutes, for new mailboxes and for every mailbox carried over from v2.
- **Raising the option** downloads the missing content, newest first, under the daily download cap (default 1,500 MB per mailbox, under Gmail's 2.5 GB/day limit).
- **Lowering the option** re-stores unopened messages at the new level locally after the next complete pass; nothing is downloaded.
- **Copies are stored once.** A message filed in several folders (or carrying several Gmail labels) has one listing row per folder but one `.eml`, keyed by its Message-ID.
- **Schedules** skip the pass when the Inbox watermark hasn't changed, no content is waiting, and the last complete pass was under an hour ago. "Manual only" syncs when you press Sync now. Auto-sync can pause on battery or in Low Power Mode.

## How a pass works

- **IMAP:** per folder, EXAMINE (read-only), reset the folder if UIDVALIDITY changed, remove rows whose UIDs the server no longer lists, refresh flags (CONDSTORE `CHANGEDSINCE` when supported), list new UIDs newest first in batches of 250 (Message-ID first, full header block only for messages not already stored), then fetch content: `BODY.PEEK[]` for Everything, BODYSTRUCTURE plus the text sections for Everything except attachments. Drafts, Important and non-selectable folders are skipped.
- **Gmail API:** list every message id (including Spam and Trash), remove missing ones, add new ones from `format=metadata`, refresh labels on the newest 200, then fetch `format=raw` for content.
- **Microsoft Graph:** list each top-level folder except Drafts, remove missing rows, add new ones, then fetch `/$value` for content.
- **After a complete pass:** messages above the option are re-stored at it, and `.eml` files no row refers to any more are deleted (or kept, see below). Cleanup only runs after a complete pass, so a message moved between folders keeps its file.

## Mail removed from the server

Settings › Storage › "Keep mail removed from the server" (off by default, one switch per vault in `CacheSyncPolicy.keepRemovedMail`).

- **What counts as removed:** after a complete pass, a stored message that no synced folder lists any more. That covers mail deleted on the server, Trash being emptied, and mail moved into a folder MailMCP doesn't sync (IMAP Drafts and Important, Graph subfolders). A message moved between synced folders keeps its row and is never treated as removed.
- **What is kept:** the `.eml` exactly as stored at that moment. Under Headers only that is the header block, unless the message had been opened; nothing can be downloaded afterwards. The reader and `get_message` say so instead of showing an empty body.
- **Where:** the file moves (a rename, no copy) to `~/Library/Application Support/MailMCP/removed-mail.noindex/<account>/…`, outside the cache folder. Its `contents` row gets `removed_at`, and a row with id `removed|<content key>` lists it in the local folder "Removed from Server" so search, the reader and agents see it. Kept copies are excluded from upgrading and from re-storing at a lower option.
- **Lifetime:** kept copies survive schema wipes and Clear All Mail Storage (they are listed again from their files), and are deleted with Delete in the reader, with Delete Kept Copies in Settings, or when the mailbox is removed. If the message is listed on the server again, its file moves back and the local row goes away.
- **Space:** about 5 KB per message under Headers only; under the other options, the size it already took. Settings shows the count and size.
- **Safety:** these are the only copies left, and they are not encrypted yet. Time Machine backs up Application Support.

## Search

Local search uses SQLite FTS5 over sender, recipients, subject, preview and body text (body text only exists from Everything except attachments upward, or for opened mail). Words must all match. Alternatives go in one group: `(flight trip itinerary) Tokyo`, `{refund reimbursement}` or `invoice OR receipt`. A `"quoted phrase"` matches in order and `-word` excludes. There is no semantic index; agents send their own synonyms. The same syntax becomes nested `OR` / `NOT` criteria for IMAP server searches.

### Agent reads

MCP reads (`search_messages`, `list_threads`, `get_thread`, `inbox_digest`, `list_folders`, `list_contacts`, `suggest_recipients`) answer from the local copy only. They never contact a server and never start a sync. Two exceptions: `get_thread` and `get_message` download a message stored as headers only, once, to read its text. `probe_accounts` is a live connection check.

- **Freshness.** Every answer carries each account's `freshness`: `syncedAt` (when the last complete pass finished), `syncState` (idle, queued, syncing), `syncIssue`, the sync option, and whether bodies are searchable. Search also reports, per account and per folder, whether the folder's listing is completely stored. "No matches" is only `no_matches` when every searched folder is complete; otherwise it is `incomplete`.
- **`sync_accounts`.** Queues one or every account on the Sync All queue (four at a time) and returns right away. `wait_seconds` (up to 120) waits for the passes to finish first. A pass keeps running in the app after the call returns.
- **Paging.** Results are newest first, one entry per message (copies of a message in several folders count once, preferring one outside All Mail, Trash and Spam). Each page holds up to 100. `total` counts every match, and `nextCursor` holds the date and index row of the page's last message, so new mail arriving between pages doesn't repeat or skip results. `list_threads` pages the same way by each conversation's newest matching message. `get_thread` returns the newest messages first and pages back to older ones.
- **Search syntax.** Gmail's syntax, answered from the index: words, phrases, `OR`, and `-` negating a word, phrase, operator or group. Parentheses and braces always list alternatives, also after an operator (`from:(alice bob)`), which differs from Gmail, where `(a b)` means both. Operators: `from:` `to:` (also Cc and Bcc) `cc:` `bcc:` `subject:` (with `me` meaning the account), `in:` (top-level picks the folders searched; `-in:` excludes messages with a copy there), `label:` (a folder copy by Gmail's hyphenated label form, or a stored label), `is:unread` `is:read` `is:starred`, `has:attachment` `filename:` `has:userlabels` `has:nouserlabels`, `larger:` `smaller:` `size:`, `after:` `before:` `older:` `newer:` `older_than:` `newer_than:`, and `rfc822msgid:`. Attachments, sizes and folder copies are matched by content key, so they hold for every copy of a message. `has:attachment` and `filename:` see only messages whose content is stored; headers-only messages have no attachment list. Operators that need Gmail's server index (`category:`, `list:`, `deliveredto:`, `is:important`, `AROUND`) are errors for agents; the app's search field searches them as words.
- **Tags.** Local labels kept in `cache/tags.sqlite`, attached to both index connections as `tagdb`, so a schema wipe of the index never takes them. A tag on a message is stored by content key and holds for every folder copy; a tag on a conversation is stored by canonical thread key and covers replies that arrive later. Names are case-insensitive, `/` nests them, and each tag may have a color. Removing a tag from a message also removes it from its conversation. A tag stays when its message is removed from the server; it is hidden until the message is stored again. Agents use `tag_messages` (ids, conversations, or every match of a query, up to 5,000 per account) and `list_tags`, and find tagged mail with `tag:` / `-tag:`; search results carry each message's tags. In the app, rows show tag chips; the sidebar lists every tag above the mailboxes, opening one to its mail across all accounts (one reader model per account with the tag, merged newest first, rows naming their account) or one account's; the folder column lists tags with mail in that mailbox (opening one lists its mail from every folder, from the local copy only), and the row menu and toolbar have a Tag menu with checkmarks and New Tag. Color, rename (merging into an existing name, nested tags included) and delete are in the sidebar tag's context menu.
- **Chinese, Japanese and Korean.** The index tokenizer keeps a run of CJK characters as one token, so a word inside a sentence never matched. Each CJK character is now spaced out in the indexed text and in queries alike, so a query word matches as a sequence of adjacent characters. Rows indexed before this are rewritten once in the background after launch (about 4,000 of 410,000 rows on the main Mac, a 50-second scan on its own read connection); a marker in `index_meta` records that it finished.

## Storage on disk

- `~/Library/Application Support/MailMCP/cache/mail-index.sqlite` holds the index.
- `~/Library/Application Support/MailMCP/cache/mail.noindex/<account>/<2 hex>/<hash>.eml` holds the messages. The `.noindex` suffix and a `.metadata_never_index` file keep Spotlight out.
- Files are not encrypted yet. All reads and writes go through `EMLStore`, so encryption can be added there without touching callers.
- Settings › Storage shows the total, the split between message files and search index, each mailbox's size with its sync option, and the 100 largest attachments (marked on this Mac or on the server only).

## Attachments

With Everything, or for an opened message, attachments are inside the local `.eml`; the reader and `get_attachment` extract them from it. Otherwise the first attachment opened downloads the whole message once and keeps it complete, so its other attachments are local too. Attachment names and sizes are indexed for every message whose content has been seen, so the largest-attachments list covers mail whose attachments stay on the server.

The reader shows attachments as icons under the message, like Mail. Quick Look (Space) and opening in another app (double-click) need a real file, so the attachment is written to a private temporary folder (`$TMPDIR/MailMCP Attachments/`, owner-only, quarantined). Preview copies are deleted when the preview closes; opened copies, which the other app may still be using, are deleted the next time MailMCP starts. Save and Save All write only where the user chooses. Attachments can be dragged out of the reader or the largest-attachments list; when the message is stored complete the file is written at once, otherwise it downloads on drop.

Removing an attachment from this Mac (one in the largest-attachments list, or Clear All Attachments) rewrites the `.eml` with that part reduced to an `X-MailMCP-Omitted` placeholder carrying its original size; the rest of the message stays byte for byte. The message keeps its level, so sync doesn't download the attachment again; opening it downloads the message again. Kept copies of removed mail are never trimmed this way, since the server no longer has them.

## Known gaps

- Gmail API and Microsoft Graph mirroring has not been tested against real accounts yet.
- Headers only stores no text, so its list rows show no preview until a message is opened.
- Graph mirrors top-level folders only; Gmail API refreshes labels only for the newest 200 messages per pass.

## Where it lives in code

- Policy model: `CacheSyncPolicy`, `AccountSyncScope`, `EMLLevel`, `MailAccount` in `MailMCP/Models/Models.swift`
- Mirror passes: `MailMirrorSource`, `MailMirror`, `IMAPMirrorSource` in `MailMCP/Mail/MailMirror.swift`; Gmail and Graph conform in their provider files
- `.eml` building and downgrading: `EML` in `MailMCP/Mail/EML.swift`; files: `EMLStore`
- Coordination and cache reads: `MailboxSyncCoordinator`, `CachedMailProvider` in `MailMCP/Mail/CachedMailProvider.swift`
- Agent reads, freshness and cursors: `LocalMailSearch`, `MailboxFreshness`, `LocalCursor` in `MailMCP/Mail/LocalMailSearch.swift`
- Index and storage stats: `MailboxCacheStore` in `MailMCP/Mail/MailboxCacheStore.swift`; search syntax: `MailQuery` and CJK spacing: `SearchSegmenter` in `MailMCP/Mail/MailQuery.swift`; SQL per operator: `MailboxCacheStore.condition(for:)`; tags: `TagName`, `TagSummary` in `MailMCP/Mail/MailTags.swift`, storage in `MailboxCacheStore` (MARK: Tags), UI in `MailMCP/Views/TagViews.swift`, the cross-account view in `MailMCP/Views/TaggedMailView.swift`
- Settings › Storage: `SettingsView.cacheForm`

## Experiment log

- **v1 (September–October 2026).** Lazy cache with its own switch and a 1 GB cap with automatic least-recently-used eviction. Background-synced mailboxes were exempt from eviction. "Most recent N" deleted messages beyond N from Inbox, Spam and Trash. Recent and days windows synced headers only. Attachments were cached on disk.
- **v2 (October 23, 2026).** Lazy sync always on and shared by the reader and agents. A 10 GB global limit with no automatic deletion; prompt to free space by size. Default policy Recent 1,000 Inbox messages with bodies, every 30 minutes. Recent and days windows cover Inbox only, download bodies, and never trim. Attachments are no longer cached.
- **v3 (December 3, 2026).** Mail stored as `.eml` files outside the database, one per message across folders. Exactly three sync options (Headers only, Everything except attachments, Everything), each mirroring the whole account and following server deletions and moves. Opened mail is kept complete. The size limit and free-space prompt were replaced by a storage readout, per-mailbox options and a largest-attachments list. Keyword search gained OR, phrase and group syntax. The v2 cache (about 1.7 GB on the main Mac) is deleted on upgrade, and every mailbox starts on Headers only.
- **v3.1 (December 3, 2026).** Optional keeping of mail removed from the server (index schema 11, an in-place column add, not a wipe). Vault compatibility with MailMCP 1.6, which shares the vault and decodes `syncScope` strictly: the option is now saved under `syncOption`, and `syncScope` always holds `everything`, which 1.6 reads as its Everything-without-bodies, the nearest match to Headers only. If 1.6 re-saves the vault, the new build reads the mailbox as Headers only and "keep removed mail" as off.
- **v3.2 (December 4, 2026).** Agent reads are local only and report per-account freshness. They no longer check the server watermark, fall back to server search, or start background syncs. Agents call `sync_accounts` instead. Search pages by position (date and index row), with no 100-result ceiling, and returns totals. Local search understands Gmail's operators (attachments, sizes, labels, flags, ages, negation) and rejects the ones it can't answer; negated operators such as `-from:` no longer act as positive ones. CJK words are found inside sentences, after a one-time in-place rewrite of their index rows (no schema bump). Local tags for messages and conversations, in their own database file, with `tag_messages`, `list_tags` and `tag:` search for agents.
