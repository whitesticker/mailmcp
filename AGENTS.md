# MailMCP Agent & Developer Preferences

This file documents the project's development workflow, testing strategy, and safety rules for AI coding agents working in this repository.

## Communication & Design Workflow

- **Always respond in Chinese**, regardless of the user's input language. Keep responses concise and direct.
- **Discuss before coding.** For multi-part design decisions, discuss **one point at a time** rather than dumping many questions at once. Summarize and confirm before writing code.
- **Prefer decoupled, native designs.** Follow Apple Mail conventions where applicable, reuse native macOS capabilities (Quick Look, `NSSavePanel`/`NSOpenPanel`, `ditto`, etc.), and keep core logic decoupled from SwiftUI/AppKit and SQLite so it stays testable and ready for future cross-platform CLI extraction.
- **Keep `docs/roadmap.md` tidy.** Move deferred items to `## Less Imminent`, and check off or clean up shipped items when releasing.

## Testing Strategy

1. **Layer 1 — Fast deterministic unit & integration tests (every change)**
   - Keep core engines behind lightweight protocols (e.g. source/sink/archiver) so logic is tested both with fast in-memory mocks and with temporary isolated `MailboxCacheStore(directoryURL:)` instances.
   - After adding/removing Swift files, run `xcodegen generate`.
   - Before finishing code changes, run the full test suite:
     ```bash
     xcodebuild -project MailMCP.xcodeproj -scheme MailMCP -derivedDataPath .derived-test CODE_SIGN_IDENTITY=- test
     ```

2. **Layer 2 — Isolated UI preview & layout verification (for UI work)**
   - For new UI flows, build a standalone native SwiftUI preview window backed by mock data (zero access to real vaults or accounts) so the user can interact with and refine the UI before backend wiring.
   - For layout bugs (truncation, clipping, overflow, narrow widths, toolbars), use the offscreen hosted XCTest approach documented in `.cursor/skills/swiftui-layout-probe/SKILL.md`. Delete temporary probe files and revert temporary `project.pbxproj` edits before committing.

3. **Layer 3 — Fresh build manual testing (always replacing `/Applications/MailMCP.app`)**
   - **Always replace `/Applications/MailMCP.app` before live testing** — never run live/manual/stress tests against a build inside `.derived/` or an older installed copy. Always build Release, replace `/Applications/MailMCP.app`, launch it, and then test.
   - **Never kill or relaunch a running `MailMCP.app` without user confirmation** — it may be actively syncing mailboxes.
   - When the user approves testing a fresh build:
     1. Build Release (`xcodebuild -project MailMCP.xcodeproj -scheme MailMCP -configuration Release -derivedDataPath .derived CODE_SIGN_IDENTITY="-"`).
     2. Quit any running `MailMCP` instance so two instances never run side by side.
     3. Replace `/Applications/MailMCP.app` with `.derived/Build/Products/Release/MailMCP.app` (so `mailmcp://` links, LaunchServices, and `mailmcp-mcp` agent paths stay consistent).
     4. Launch `/Applications/MailMCP.app` and wait for the user to unlock (Touch ID) before any live verification.
   - **Never experiment on personal/primary mailboxes.** Automated tests must always use temporary directories and synthetic data (never write to `AppState.shared`'s real vault registry). Manual end-to-end testing should use a dedicated low-sensitivity test vault.

## Privacy & Release Hygiene

- **Audit every commit and release for personal data.** Before committing, pushing, or publishing a Homebrew/GitHub release, verify that diffs, test fixtures, docs, and comments contain **no real email addresses, names, order numbers, merchant details, message bodies, or local user paths**. Use clearly synthetic placeholders (e.g. `alice@example.com`, `12345678`).
- Run the full test suite and verify both `MailMCP` and `mailmcp-mcp` build cleanly before tagging a release.
