# Offline-First Architecture

This document describes the offline-first data layer introduced in the 2.0 rewrite. It covers the single-store (`docs__<doctype>`) design, pull/push lifecycle, sync controller, and the new UI surface.

> **Note:** the entire offline-first layer described here can be turned
> off per deployment via a server-side flag. See
> [`OFFLINE_MODE_TOGGLE.md`](OFFLINE_MODE_TOGGLE.md) — when
> `offline_enabled` is `false` (the default in 2.1+), the SDK becomes a
> thin online client and most of this document does not apply.

---

## Overview

The SDK keeps a **single normalized store** for every document:

| Store | Table | Purpose |
|-------|-------|---------|
| Per-doctype store | `docs__<doctype>` | Normalized columns; source of truth for push, and enables offline Link pickers, filter queries, and `fetch_from` |

Every form save writes to the per-doctype table (`OfflineRepository` + `LocalWriter`); the same row drives both push (via the outbox) and offline reads. The read path (`UnifiedResolver`) queries the per-doctype tables and falls back to a background API refresh when the device is online.

> The legacy JSON blob `documents` table from v1 was dropped in the v2→v3
> migration and is no longer maintained.

---

## Pull Lifecycle

### Pull Phases

`SyncService.getPullPhase(doctype)` returns a `DoctypePullPhase` that drives UX choices:

| Phase | Meaning | UX |
|-------|---------|----|
| `initial` | Doctype has never been pulled | Show blocking "Preparing offline data" screen |
| `resume` | Pull started but was interrupted (network drop, app kill) | Show same screen with "resuming" hint |
| `incremental` | At least one full pull completed | Background indicator only; delta pull fetches only new/changed rows |

```dart
final phase = await sdk.sync.getPullPhase('Customer');
// or bulk:
final phases = await sdk.sync.getPullPhases(['Customer', 'Item', 'Lead']);
```

### Cursor-Based Pagination

The pull engine uses `(modified, name)` as a stable cursor:

- Pages are fetched in `modified asc, name asc` order.
- After each page the cursor is persisted with `complete: false` (resume marker).
- When the final (short) page lands the cursor flips to `complete: true` (incremental watermark).
- On resume the engine skips rows that sort `<= cursor` to avoid double-applying rows from the tie group.

### Batch Pull

```dart
// Pull up to 45 doctypes through a 4-worker pool
final results = await sdk.sync.pullSyncMany(
  doctypes: toPull,
  concurrency: 4,  // default
);
```

Individual doctype failures do not abort the rest of the batch.

### Server Endpoint Requirement

`listFullDocs` (used for doctypes that have child tables) calls the server endpoint:

```
POST /api/method/mobile_sync.get_docs_with_children
{ "doctype": "...", "names": [...] }
```

This endpoint must be present in the `frappe-mobile-control` companion app. When the endpoint returns 404 (older deployments), the SDK automatically falls back to individual per-name GET requests — bulk performance is lost but correctness is preserved.

---

## Write Path

### LocalWriter

`LocalWriter` mirrors a form save into the per-doctype `docs__<dt>` parent table and all child `docs__<child_dt>` tables in a single SQLite transaction.

- Reuses an existing `mobile_uuid` from the payload, or generates a fresh one.
- Sets `sync_status = 'dirty'` for offline saves; `sync_status = 'synced'` for server-confirmed saves.
- Silently no-ops when the parent table doesn't exist yet (initial pull hasn't run).

`LocalWriter` is wired automatically inside `OfflineRepository` — callers do not instantiate it directly.

### UUID-to-Server-Name Resolution (Push)

Before sending a document to the server, `SyncService` rewrites any `mobile_uuid`-shaped values in Link fields to their corresponding `server_name`. This prevents server-side "Document not found" errors for offline-created docs that reference other offline-created docs.

Resolution per UUID: the per-doctype table is queried for `mobile_uuid = uuid` with a non-null `server_name`.

---

## Read Path: UnifiedResolver

`UnifiedResolver` is the single read path for all offline queries (Link pickers, list screens, `fetch_from`).

```
resolve(doctype, filters, page, pageSize)
  ├── query docs__<doctype> with FilterParser
  ├── if online & stale → background fetch via SyncService.pullSync
  └── return QueryResult(rows, hasMore)
```

`LinkOptionService` is now backed by `UnifiedResolver` instead of the API client — Link dropdowns work fully offline.

### Child Table Parent Filter

Frappe link_filters use the virtual `parent` column (server_name of parent). `UnifiedResolver` automatically translates `parent = <value>` to `parent_uuid = <resolved>`:
1. Direct match — value is already a `parent_uuid`.
2. Server-name lookup — walks each distinct `parent_doctype` table to find the corresponding `mobile_uuid`.

---

## SyncController

`SyncController` is the public imperative surface for sync operations. It wraps `OutboxDao`, `SyncStateNotifier`, and the injected pull/push runners.

```dart
final ctrl = sdk.syncController; // exposed from FrappeSDK

// Trigger a full pull + push cycle (no-op while paused)
await ctrl.syncNow();

// Pause / resume (prevents new syncNow cycles; in-flight ops are not interrupted)
await ctrl.pause();
await ctrl.resume();

// Cancel the initial-sync blocking screen
await ctrl.cancelInitialSync();

// Retry a single failed row
await ctrl.retry(outboxId);

// Retry all failed / blocked / conflict rows (sorted by priority).
// Rows that failed on the connection are retried by every push anyway.
await ctrl.retryAll();
await ctrl.retryAll(filterDoctypes: ['Customer']);

// Resolve a conflict row
await ctrl.resolveConflict(
  outboxId: id,
  action: ConflictAction.pullAndOverwriteLocal,  // discard local edits
  // or: ConflictAction.keepLocalAndRetry        // re-run ThreeWayMerge
);

// Delete-cascade flow
final plan = await ctrl.previewDeleteCascade(outboxId);
if (plan != null) {
  // show plan.blockedBy to user …
  await ctrl.acceptDeleteCascade(outboxId);  // reset to pending + push
}

// Observe sync state (for progress UIs)
final SyncState current = ctrl.state;
final Stream<SyncState> stream = ctrl.state$;
```

`SyncState` fields:
- `isPaused` — whether `syncNow` is blocked.
- `isInitialSync` — drives the blocking initial-sync screen.
- `perDoctype` — `Map<String, DoctypeSyncState>` for per-doctype progress.
- `errorSummary` — aggregate of failed/conflict/blocked rows.

---

## Session User

All login paths now automatically persist a `SessionUser`:

```dart
// After any login (username/password, OTP, API key, OAuth)
final user = sdk.sessionUser;        // SessionUser? (null before login)
final stream = sdk.sessionUser$;     // Stream<SessionUser?>

// Or via the service
final svc = sdk.sessionUserService;
await svc.set(SessionUser(...));     // override if needed
await svc.clear();                   // on logout
```

`SessionUser` fields:
- `name` — Frappe user email / username.
- `fullName`, `userImage` — display info.
- `roles` — list of assigned roles.
- `permissions` — doctype-level permission map.
- `userDefaults` — Frappe user defaults (company, territory, etc.).
- `extras` — additional response fields.

For username/password and OTP logins the `roles` and `fullName` come from the login response. For OAuth and API-key logins `SessionUser` is populated from `mobile_auth.me` (which includes `user_image`, `user_defaults`, and `permissions`).

---

## New UI Components

All components are exported from `frappe_mobile_sdk.dart`.

### `SyncStatusBar`

Compact status bar widget showing the current `SyncState`. Intended for the app's bottom bar or persistent header.

```dart
SyncStatusBar(state: ctrl.state)
```

### `SyncProgressScreen`

Blocking screen shown during initial/resume sync. Displays per-doctype progress.

```dart
SyncProgressScreen(ctrl: sdk.syncController)
```

### `SyncErrorsScreen`

Lists all failed / conflict / blocked outbox rows with retry and resolve actions.

```dart
SyncErrorsScreen(ctrl: sdk.syncController)
```

### `DocumentListFilterChip`

Chip bar for filtering a `DocumentListScreen` by sync status or custom criteria.

```dart
DocumentListFilterChip(
  filter: currentFilter,
  counts: DocumentListFilterCounts(dirty: 3, failed: 1),
  onChanged: (f) => setState(() => currentFilter = f),
)
```

### Dialogs

```dart
// Before logout: checks for unsynced documents and attachments, offers to sync,
// and asks the user to type LOGOUT before discarding any. `sdk.logout()` itself
// wipes the device without asking, so always call this first.
if (await confirmLogout(context, sdk)) {
  await sdk.logout();
}

// Building your own screen? This is what a logout would destroy. It throws when
// the local database cannot be read; do not treat that as "nothing to lose".
final work = await sdk.unsyncedWork();
print('${work.documentCount} documents, ${work.attachments} attachments');

// The two dialogs `confirmLogout` is made of
final action = await showLogoutGuardDialog(context, unsyncedCount: 3);
final confirmed = await showForceLogoutConfirm(
  context,
  perDoctypeCounts: {'Task': 3},
);

// Delete with linked-document cascade confirmation
final action = await showDeleteCascadePrompt(context, plan: deleteCascadePlan);
```

---

## Closure Builder

`ClosureBuilder` performs a BFS over Frappe's Link / Table / Table MultiSelect edges to build the dependency closure for a set of entry-point doctypes. The closure determines which doctypes must be pulled before the user can use the app offline.

From v2 the BFS is **level-parallel**: all doctypes at the same BFS depth are fetched concurrently through a bounded worker pool (default 4), reducing closure build time on large schemas.

```dart
final result = await ClosureBuilder.build(
  entryPoints: mobileFormDoctypes,
  metaFetcher: sdk.meta.getMeta,
  metaConcurrency: 4,
);
// result.doctypes — full closure
// result.childDoctypes — child-only doctypes (ride along with parents)
```

### Leaving linked doctypes out

The closure follows every Link, and the Links of what it finds. One Link to `User` is enough to bring in `Role Profile`, `User Type`, `DocType` and dozens of other framework doctypes. The device then asks for each of them at every sync, and most users are refused.

```dart
FrappeSDK(baseUrl: url, skipLinkedDoctypes: const {'User'});
```

The value in the Link field is still stored and sent. Only the linked records are missing on the device, so a picker for that field is empty offline. Entry points and child tables cannot be left out.

---

## Attachments

Attachments queued for offline upload live in `pending_attachments`. Each row holds:

- `parent_uuid` / `parent_doctype` — the row that **owns** the Attach field (parent doc OR a child row).
- `top_parent_uuid` / `top_parent_doctype` — the outbox row that will carry this attachment to the server. Set to the **parent doc's** `mobile_uuid` even when the file lives on a child row.
- `local_path`, `file_name`, `mime_type`, `is_private`, `state` (`pending|uploading|done|failed|rejected`; `rejected` means that the server refused the file, so it is not sent again), retry/error metadata.

### Push flow

1. `PushEngine` picks an outbox row, looks up its `mobile_uuid`.
2. `AttachmentPipeline.uploadPendingForTopParent(topParentUuid)` finds every row keyed on that uuid (parent's own attachments **and** any child-row attachments whose `top_parent_uuid` was set to the same value at enqueue time) and uploads each.
3. Each upload is `POST /api/method/upload_file` with **only** `file`, `file_name`, `is_private`. The File row is created **fully unattached** (all `attached_to_*` columns NULL). Frappe v16 requires File rows to be either fully attached (with both `attached_to_doctype` and `attached_to_name`) or fully unattached — a partial state is rejected by the File controller — so the SDK cannot ship `dt` alone before the parent doc has its server name.
4. The returned `file_url` is inlined into the parent payload via `pending:<id>` markers.
5. The parent INSERT/UPDATE commits. Server-side relink handlers wire each File row to its real `(doctype, name, attached_to_field)`.

### Sending documents first

By default a document waits until every one of its attachments has uploaded, so one large or stuck file holds back the whole record. To send records first:

```dart
final sdk = FrappeSDK(
  baseUrl: 'https://your-site.example',
  sendDocumentsBeforeAttachments: true,
);
```

1. Every queued document is sent without the attachments that are still on the device.
2. In the transaction that stores the server's reply, the outbox row becomes an `UPDATE` that carries only the attachments. If the app closes at any point, the next sync continues from there.
3. Once no documents are left to send, the attachments upload and that `UPDATE` puts them on their documents.

The document keeps `sync_status = 'dirty'` until step 3 succeeds. If a file cannot upload, its outbox row is `blocked` and names the file, and the user can still edit and sync the document. The document's other files are put on it without waiting for that one.

Attachments still go first when sending them later could not work:

- the attachment is in a mandatory field, on the document or on a child row. A field with a `mandatory_depends_on` rule counts as mandatory, whether or not the rule applies to this document, because the server does not check that rule. The document's other attachments still follow it;
- the document has a submit or cancel queued, or your `payloadTransformer` sets `docstatus` to 1.

Before you turn it on, check that your server accepts it:

- Server code that runs on save (`validate`, `on_update`, webhooks, notifications) runs once for the document and again for its attachments.
- People using the server see the document without its files until they arrive.
- A server rule that needs the file, such as "a completed visit needs a photo" in `validate`, refuses the document, because the file has not arrived yet. Enforce it on the form, or at approval, instead.
- If someone edits the document on the server while a file waits, their edits are kept, with one exception. A child table that holds a waiting attachment is sent in full, so it replaces their changes to that table. With a `payloadTransformer`, the whole document is sent again, so this applies to every child table.
- When the user replaces the file of a child row that is already on the server, that row is empty on the server until the new file arrives. If the server refuses the new file, the row stays empty there until the user picks another one.

### Server-side relink

| Owner | Handled by | Where |
|---|---|---|
| **Parent doc Attach fields** | Frappe stock `attach_files_to_document` | Registered on `*.on_update` in core `frappe.hooks` |
| **Child row Attach fields** | `mobile_control.attachment_relink.relink_mobile_files` | Registered on `*.on_update` and `*.on_update_after_submit` in `mobile_control` |

The `mobile_control` hook walks `doc.meta.get_table_fields()` and, for each child row's Attach/Attach Image field, finds the matching unattached File row by `file_url` and rewires its `attached_to_doctype` / `attached_to_name` / `attached_to_field` columns. It exists because Frappe v16 child rows save via raw `db_update()` and skip lifecycle hooks — stock never reaches them. The hook fast-exits when `doc.mobile_uuid` is missing, so the cost on non-mobile saves is one attribute lookup.

Relink is durable: the match key is `file_url`, with no time window between upload and parent save. An offline device that uploads files now and finally pushes the parent days later will still link everything correctly when the push lands.

### Failure modes

| State | What happened | What to do |
|---|---|---|
| `pending_attachments.state='failed'` | Upload exhausted retries (default 2s/5s/10s × 3) | Outbox row is `blocked`. The next push tries the upload again. |
| `pending_attachments.state='rejected'` | The server refused the file (too large, no permission) | Outbox row stays `blocked`. The user attaches another file; the SDK clears the refused one and re-queues. |
| File uploaded but parent push permanently fails | Outbox row stuck in `failed` / `blocked` | File row stays orphan with all `attached_to_*` NULL. Frappe's existing `cleanup_unattached_files` cron reaps it on its retention schedule. |
| `mobile_control` not installed | Child-row Attach fields don't get linked | Files for parent Attach fields still link via Frappe stock; child-row files stay orphan. Install `frappe-mobile-control` (see [SETUP](SETUP.md)) to enable the child-row relink hook. |

## Server Requirements

| Endpoint / hook | Required for | Fallback |
|---|---|---|
| `mobile_auth.login` | All login flows | None |
| `mobile_auth.me` | OAuth / API-key session | Partial SessionUser from login response |
| `mobile_sync.get_docs_with_children` | Efficient pull for doctypes with child tables | Per-name GET (slow for large doctypes) |
| `mobile_control.attachment_relink.relink_mobile_files` | Linking SDK-uploaded files to **child row** Attach fields | None — child files stay orphan without it. Parent-only Attach fields still work via Frappe stock. |

The `mobile_sync.get_docs_with_children` endpoint and the `attachment_relink` hook both live in the `frappe-mobile-control` companion app. The endpoint accepts `{ "doctype": "...", "names": [...] }` (max 200 names per call) and returns full documents including embedded child rows.
