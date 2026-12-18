# Migration Guide

Phase 12 extracts executable code from an existing Obsidian Vault into the standalone `knowledge-sdk` repository. The original Vault keeps its own name and repository; it is not converted into a product called `knowledge-vault`.

## Storage preflight and offline snapshots (format 1)

These local administrative commands do not grant Gateway capabilities. They do
not migrate an existing Dataset or initialize a missing one. Use the same
global `--vault`, `--config` and `--dataset-db` options for all steps. The
database selection also respects `KG_DATASET_DB` and SDK configuration.

1. Pause all writers, editors and synchronization. The SDK cannot enforce this
   for external processes. Reserve space outside the Vault for the snapshot
   and a second temporary copy. Use an owner-controlled parent directory.
2. Run `kg --vault "$VAULT" storage status` for aggregate diagnostics, then
   `kg --vault "$VAULT" storage plan`. Save the returned `plan_sha256`.
   The file byte count excludes the selected SQLite database and its sidecars.
3. Run `kg --vault "$VAULT" storage backup "$NEW_DIR" "$PLAN_SHA256"`.
   Use a new directory. Save the returned `manifest_sha256` separately.
4. Run `kg --vault "$VAULT" storage verify "$NEW_DIR" "$MANIFEST_SHA256"`.
   Both backup and verify check the inventory and rehearse a restore in a
   temporary sibling directory. The reader explicitly uses the restored
   database. It never activates the archived SDK configuration.

Exit 0 means the requested check passed, 1 means review the diagnostics, and
2 indicates invalid arguments or incomplete inspection. A valid backup can
contain pre-existing inconsistencies. Do not migrate with outstanding issues.
A changed plan requires another inspection. Never use a partial directory left
by a failed backup. Manifest hashes require a separately trusted digest.

The [snapshot manifest schema](storage-manifest-v1.schema.json) describes format 1.
The directory contains private files, including hidden files, attachments,
Runtime and the external configuration when present. It is not encrypted.
The selected SQLite database is stored separately as `dataset.sqlite3` via
SQLite Backup, including committed WAL data. Only the selected database
gets this treatment. Stop other databases before copying. Symbolic links
and special files are unsupported. File permissions, empty directories,
extended attributes and ACLs are outside the format 1 content check.

Diagnostics compare active registrations, catalog entries, row activity and
receipts for matching audit intent IDs. An unmatched approved ID may be a
batch child or an interrupted operation. Investigate it before retrying.
A clean report cannot establish that all events were delivered. The commands
do not submit proposals, repair history, replace live data or authorize a
downgrade. Default Engine sessions and the CLI have no automatic crash recovery.

### File journal rehearsal on an isolated synthetic Vault

Use a dedicated directory outside the Vault, owned by the current user with
mode 0700, and a stable random secret of at least 32 bytes kept separately.
The journal contains unencrypted copies of files and receipts. Keep the
directory, its ancestors and key under trusted local control.

```ruby
require "knowledge_graph"
factory = KnowledgeSDK::FileJournal.new(directory: private_directory, key: secret_bytes)
engine = KnowledgeSDK.engine(vault: synthetic_root, transaction_factory: factory)
engine.execute(approved_file_intent)
```

After a crash, use the same canonical paths, temporary lock directory and key
when resubmitting the exact approved file Intent. Recovery runs before receipt
lookup. A prepared operation can run again after rollback. A committed one
replays its receipt. On conflict stop and preserve both copies for review.
Do not rotate keys, move the Vault, switch writers or downgrade while a
journal is pending. Never mix with ordinary writers or synchronization.
This rehearsal excludes Dataset operations, nested execution, external side
effects and event delivery. Format 5 also reconciles the original success audit. Interrupted writes can leave
unused temporary files or empty directories.

### Rehearsing signed inserts on a synthetic Dataset v3 database

Start with an isolated, existing v3 database and a verified backup. Pause
writers. Use one stable random key of at least 32 bytes from trusted storage
outside the Vault, separate from the file journal key. Keep it out of logs.
The following Ruby example installs the extension once.

```ruby
require "knowledge_graph"
db = StructuredDataset::Database.new(vault_root: synthetic_root, path: database_path)
log = KnowledgeSDK::DatasetInsertLog.new(database: db, vault_root: synthetic_root, key: secret_bytes)
log.install!
```

Open subsequent test sessions with the original paths and key.

```ruby
writer = StructuredDataset::Engine.new(
  vault_root: synthetic_root, database_path: database_path, insert_commit_key: secret_bytes
)
```

Pass this writer as the Dataset engine to the usual approved proposal
submission path. Use the separate mode below to exercise coordinated receipt recovery. The ordinary
CLI and Reader require no change. The extension adds a table and retains
user_version 3. Installation refuses any existing object with the reserved
name. Do not drop or replace an existing object to make installation succeed.

Only individual standard inserts participate. Direct inserts without an
Intent ID get a distinct operation UUID each time and cannot be deduplicated
across submissions. An exact signed retry requires unchanged values,
provenance, approval and stored evidence. Stop for reconciliation if any
check fails. Older unsigned inserts cannot be replayed in signed mode.
A successful retry does not establish that all events were published.

To end the rehearsal, reconcile pending operations first. Reopen without
the key option and leave the table intact. Legacy writes remain unsigned.
A backup restored under a new path is readable by the ordinary Reader.
Signed operation at the new location and key rotation are outside this
experiment.

### Coordinated receipt and audit rehearsal

Use the signed writer above without an event bus. Choose a private directory
and a second stable random key as for the file rehearsal. The following
construction enables recovery only for this Engine instance.

```ruby
factory = KnowledgeSDK::FileJournal.new(
  directory: private_directory, key: journal_key, insert_log: writer.insert_log
)
graph = KnowledgeSDK.engine(vault: synthetic_root, transaction_factory: factory)
submitter = KnowledgeExtraction::ProposalSubmitter.new(
  engine: graph, store: proposal_store, dataset_engine: writer
)
```

Continue to review and approve the exact proposal separately. Only submit
an already approved single standard `InsertDatasetRow` or
`InsertWeightMeasurement` with an Intent ID. The Dataset must exist.
Use the same writer instance for the factory and submitter in each process.
Keep the journal private. It contains unencrypted approval, request, receipt
and audit data. Stop all competing writers and external synchronization.

After interruption, reopen the same storage and keys, reconstruct both
objects and resubmit the unchanged approved proposal. The next Engine
execution checks pending recovery first. A committed insert with consistent
evidence restores the receipt and success audit. A retry then returns the
stored result. With no surviving decision or effects, the approved request
can execute normally. On conflict, preserve the database, journal, receipts
and audit together for investigation. Never downgrade with a pending journal.
A completed rehearsal can return to ordinary mode with the SQL table intact.

Use this only on a synthetic copy. Avoid event subscribers and hooks with
external effects. The optional outbox requires the additional setup below. External readers must stay offline.
Imports, Finance, replacements, other typed routes and graph registration
remain outside this protocol.

### Dataset event delivery rehearsal

Use an isolated synthetic Vault and the signed writer from the preceding
section. Leave the writer’s direct event bus disabled. Use a private 0700
directory outside the Vault and a separate stable random key of at least
32 bytes. Keep the queue, keys and journal under trusted local control.

```ruby
collected_ids = []
store = KnowledgeOrchestration::EventStore.new(vault_root: synthetic_root)
bus = KnowledgeOrchestration::EventBus.new(store: store, vault_root: synthetic_root)
bus.subscribe(id: "test-collector") { |event, replay:| collected_ids << event.id }
outbox = KnowledgeSDK::DatasetOutbox.new(
  vault_root: synthetic_root, directory: private_directory,
  key: outbox_key, event_bus: bus
)
factory = KnowledgeSDK::FileJournal.new(
  directory: private_directory, key: journal_key,
  insert_log: writer.insert_log, outbox: outbox
)
```

Construct the
graph and submitter with this factory and the same writer. Use the existing
review, approval and submission steps. After submission, run `outbox.drain`
outside the Engine call. The SDK starts no background worker. The method
returns the same summary as `outbox.status`. It includes event IDs, sequences,
subscriber states and attempt history. No row values appear in that summary.

After a crash, reconstruct the same objects, paths, keys and trusted
subscriptions. Recover any pending Engine operation with the unchanged
approved submission before draining again. An absent subscriber stays
pending. New subscriber IDs receive only future events. Never reuse an ID
for a different handler. A failed or interrupted handler remains unknown
even when another subscriber succeeds.

Check the destination independently for the exact event ID. If delivery
is confirmed, pass the matching event and attempt IDs to
`outbox.reconcile(event_id: event_id, attempt_id: attempt_id, outcome: "delivered")`.
Only when non-delivery is confirmed, use `outcome: "retry"` and run
`outbox.drain` again. Leave unresolved attempts unknown. Manual EventBus
replay bypasses this history and can repeat effects. Preserve completed
entries, the event log and external queue together. Do not remove pending
state, downgrade or rotate keys during the rehearsal.

## Managed Dataset v3 rehearsal

Use an isolated synthetic source and a fresh verified snapshot from the
preflight above. Keep the same global options for all steps. Use a new
private state directory outside both the source and snapshot.

```sh
kg --vault "$VAULT" storage apply "$STATE" "$PLAN_SHA256" "$NEW_DIR" "$MANIFEST_SHA256"
kg --vault "$VAULT" storage recover "$STATE"
```

Installation adds `sde_insert_commits_v1` and `sde_operation_commits_v1`
in one transaction on a clean existing v3 database. It refuses collisions.
Recovery can finish an interrupted installation using the same state and
unchanged source. A changed plan requires review. The optional snapshot
checkpoint records the Runtime layout and byte offsets of its JSONL files.

```ruby
require "knowledge_graph"
storage = KnowledgeSDK::Storage.new(vault_root: synthetic_root)
session = storage.session(state_directory, event_bus: local_bus)
session.execute(:create, "weight", operation_id: "fixture-create")
session.import("weight", path: synthetic_csv, operation_id: "fixture-import")
session.outbox.drain
```

Use stable IDs for administrative calls. Supported actions include insert,
update, replace, delete, update_matching_ids, import_rows, migrate, evolve
and migrate_medication_schedules. Reuse an ID only for the identical request.
For proposals use the usual submitter with session.graph and session.writer.
Finance batches require the original exact approval. Administrative commands
are internal Intents and have no agent capability. Direct calls to the writer
and ordinary CLI mutations retain legacy behavior. Never mix writers.

Keep STATE, including its secret and delivery ledger, under private external
control. Archive it separately. The offline snapshot excludes it. A pending
marker blocks protected reads until reconciliation. Do not remove it. Preserve
all evidence when reconciliation fails. Recovery queues events without
invoking subscribers. Drain with the original subscriptions and reconcile
uncertain attempts as described above. Once quiescent, run
`kg --vault "$VAULT" storage rollback "$STATE"`. This disables managed
sessions and preserves the latest data. Take a new verified snapshot before
testing v18 on a duplicate with an explicit restored SQLite path.

For a reproducible round trip run `ruby acceptance/storage_v18.rb BASELINE`
where BASELINE is a trusted extraction of commit `38f3b38`. The script
creates temporary sources and runs each SDK version in a separate process.

## Version 18 Finance adoption

Version 18.0.0 gives the optional Finance extension a distinct package version. Updating the SDK
does not install Finance schemas into attached Vaults or change existing financial rows. Install
the plugin explicitly once per Vault; all Dataset provisioning and events still require exact
approval. Existing Capture and Dataset formats remain compatible, and Ruby 2.6 remains supported.
See [Finance release notes](Finance%20Plugin/Release%2018.0.0.md) for server updates and matching
optional dashboard versions.

## Existing Vault migration

1. Commit or back up the Vault and ensure only one writer is active.
2. Install or run the standalone SDK.
3. Validate the still-embedded Vault with `kg --vault /path/to/vault validate`.
4. Attach it with `kg attach /path/to/vault`. Attachment does not modify it.
5. Run `kg --vault /path/to/vault migrate --prune-embedded-sdk`.
6. Run `kg --vault /path/to/vault doctor` and the Vault validator again.
7. Review and commit the Vault deletion of embedded product code separately from SDK development history.

The migration moves legacy `_System/KnowledgeGraph/Runtime/` data to `.knowledge/runtime/`, with the Dataset database moved to `.knowledge/datasets.sqlite3`. It then moves `_System/KnowledgeGraph/`, `_System/Tools/`, and `_System/Acceptance Testing/` into an external backup under the SDK configuration directory. Markdown notes, `_System/Schema`, `_System/Relationship Types`, templates, views, `.obsidian`, attachments, and user data stay in place.

The result is a normal Obsidian Vault containing knowledge and user-selected ontology/configuration, not a subordinate SDK project.

## Rollback

`kg migrate` reports the exact external backup path. Before further changes, restore embedded tooling with:

```sh
kg --vault /path/to/vault migrate --rollback /path/from/migration/output
```

Rollback refuses to replace paths that already exist. Runtime location changes are deterministic and should be reversed only before either location receives newer writes; keep the pre-migration Git checkpoint as the authoritative full-batch rollback.

## Caller migration

Replace source-relative invocations such as `ruby _System/KnowledgeGraph/bin/kg` with the installed `kg` executable and either attach/select a Vault or pass `--vault PATH`. Replace `require_relative` with `require "knowledge_sdk"` and `require "knowledge_graph"`.

`KnowledgeGraph::Engine.new(vault_root: ...)` remains supported. New callers may use `KnowledgeSDK.engine(vault: ...)` and `KnowledgeSDK::VaultLocator`.

## Compatibility

The optional Dashboard host requires no canonical Vault migration. Its new Dataset
Reader refuses missing/older/newer/incompatible storage without creating or
migrating it; existing writable Engine/CLI behavior remains unchanged. Upgrade an
older Dataset explicitly through the existing administrative/approved lifecycle
workflow outside the dashboard. No automatic repair occurs on a page visit.
The companion component must match the installed core SDK version and can be
removed independently of ordinary CLI use. See the [Dashboard Operator Guide](Dashboard/Operator%20Guide.md).

Canonical filenames, immutable IDs, frontmatter, bodies, wiki links, Dataview views, ontology records, and Intent contracts are unchanged. The intentional incompatibilities are the removal of embedded executable paths and the Runtime relocation. The migration command handles Runtime relocation; installed `kg` replaces the embedded launcher.

## Version 15 Dataset migration

Opening an existing Dataset database with version 15 performs an additive engine migration to SQLite `user_version = 3`. It appends nullable Evidence locator columns (`evidence_id`, `source_uri`, `source_filename`, `source_page`, and `source_span`) to each physical Dataset table and creates a partial Evidence ID index. Existing rows, Dataset schema versions, Activity, proposals, approvals, and graph registry notes are unchanged.

Existing Dataset notes without template metadata remain valid. New automatically provisioned notes record template ID, semantic version, and digest. Existing blood-test schemas continue accepting approved `observed_at`/`marker` Intents; the first approved Phase 15 templated import may add optional normalized fields through the ordinary `UpgradeDatasetSchema` prerequisite. Destructive conversion is neither required nor performed.

## Version 16 Capture adoption

Knowledge Capture is additive and has no eager Vault migration. Existing Markdown notes, inbox
folders, bookmarks, graph entities, Evidence, and Dataset rows are not scanned, moved, or converted.
No Capture schema is installed into `_System/Schema`; the SDK validators recognize the versioned
`Captures/capture_<ULID>.md` contract directly. The directory is created only by the first approved
`CreateCapture` transaction.

Version 16 introduced Capture schema version 1 as its only canonical format. Later formats must stay
versioned, preserve body bytes and compatible unknown frontmatter, and enter through trusted SDK
code and the Engine boundary; attached-Vault content cannot supply migration code. Rollback of a Version 16 Capture mutation uses the existing
Engine audit/receipt history and the Vault's normal backup/version-control boundary; no background
rewriter runs during `kg attach`, `kg doctor`, or `kg migrate`.

## Version 17 bookmark adoption

Version 17 makes the planned format change additively: existing schema-v1 Captures remain accepted
without rewriting, while newly approved URL-backed `Capture(kind=bookmark)` records use schema
version 2 bookmark metadata. No eager migration exists because old ordinary Captures have no URL
provenance to infer safely. Existing notes, browser history, old bookmark exports, graph records,
Evidence, and Dataset rows are not scanned or converted.

Network enrichment occurs only while explicitly planning a new bookmark and may be disabled with
`KG_BOOKMARK_FETCH=off` or `kg capture add-url URL --no-fetch`. Attachment, validation, doctor, and
migration never fetch URLs. A failed fetch remains a valid review proposal and records
`fetch_status: failed`; no canonical write occurs before exact approval and Engine submission.

## Optional history indexes

On a synthetic isolated copy, pause all writers and synchronization, finish
P0 recovery, verify the current backup and confirm a clean v3 database.
Use a caller-managed private key of at least 32 bytes kept outside the
Vault. Keep the same canonical Vault and database paths for rollback.
The historical query implementation works without this migration.

```ruby
require "knowledge_graph"
db = StructuredDataset::Database.new(vault_root: synthetic_root, path: database_path)
migration = KnowledgeSDK::HistoryIndexes.new(database: db, key: private_key)
installed = migration.install!
```

Installation creates an index on (owner_id, row_id) for standard Finance
events and observations and on (subject_id, analyte, test_date, row_id)
for compatible laboratory tables. It checks logical and physical columns.
The signed sde_history_indexes_v1 register and indexes share one SQLite
transaction. No rows, logical schema versions or user_version change.
A conflict, an existing register or no eligible tables stops installation.
There is no general SQL entry point or automatic index creation.

To compare reads or withdraw the optimization, wrap report execution in
`StructuredDataset::History.with_legacy_queries { ... }` in each relevant
thread. This selects the offset loop for the block. The independent
statistics optimization remains active. Stop other processes, verify
history and then use `migration.rollback!` with the original key. A
pending recovery marker, invalid signature, changed schema generation
or different index definition blocks removal. Preserve the evidence
for review. Do not remove indexes by name alone. Recheck the results
and the current backup before switching clients.

## Optional graph index v1

No migration, attachment change or Vault write is required. Run only on a synthetic copy during P1.3.
Use a private local SDK configuration directory outside every Vault, Git checkout and sync provider.

```sh
kg --config "$LOCAL/config.yml" --vault "$SYNTHETIC" index status
kg --config "$LOCAL/config.yml" --vault "$SYNTHETIC" index build
kg --config "$LOCAL/config.yml" --vault "$SYNTHETIC" index verify
kg --config "$LOCAL/config.yml" --vault "$SYNTHETIC" index rebuild
kg --config "$LOCAL/config.yml" --vault "$SYNTHETIC" index rollback
```

Status and verify both check the entire active generation and current sources. Exit 0 means healthy,
1 means unavailable or stale, and 2 means the operation was refused or failed. A missing index is normal
before the first build. Build refuses an existing pointer. Rebuild creates a new generation and can repair
damaged cache contents. Rollback validates the previous generation against current sources. If stale,
rebuild from the canonical files. Resolve pending P0 recovery before any index work.
For downgrade stop index maintenance and use the original SDK. v18 ignores the entire local
`graph-index-v1` directory. Exclude it and its key from sync, logs, exports and backups.

## Optional graph reads

No DDL or attachment migration is required. The optional graph_reads mapping in external configuration
v1 is keyed by real Vault path. The dataset_db binding must match the effective absolute Dataset path.
Use the [configuration example](Storage-P2-Readiness.ru.md#настройка) and [mapping schema](graph-reads-v1.schema.json).
Test one scenario in shadow before choosing indexed. Inspect KnowledgeSDK::IndexReads.metrics in the same
process. Unspecified switches and unrecognized modes use legacy. Remove the mapping or set every switch to
legacy for rollback. Clear Gateway inputs with clear_read_sources and restart persistent clients. Restore
P0 consistency before resuming reads. Cache files are disposable and never needed to open the Vault in v18.

## Incremental graph sync

Run `kg --config "$LOCAL/config.yml" --vault "$SYNTHETIC" index sync` before testing incremental reads.
This bootstraps an absent index and rebuilds an earlier v1 generation without link dependencies.
The new source fingerprint includes file permissions and ownership, so older generations can report stale.
Use `index verify` afterwards. No canonical DDL is needed. The optional graph_reads entry for this exact
Vault and Dataset accepts `sync: after_commit`. Removing the key disables maintenance after Engine writes.
Reconcile edits from other programs independently using index sync. The SDK installs no watcher or timer.
Return to legacy reads and disable sync before a downgrade. Never roll back canonical files from a cache.

## Validator candidate preparation

No schema or Vault migration is required. Keep temporary storage private and outside the Vault.
Resolve validation file symlinks before switching. The new implementation refuses them.
Unset KG_VALIDATION_COPY or set it to copy and restart the host to disable optional Darwin cloning.
After an abrupt process death, review private leftover knowledge-graph-candidate-* directories
only after confirming their owner and that no validator uses them. Never restore from these trees.

## Opting into indexed Dashboard reads

Use matching SDK and companion builds. Publish the graph generation separately with
the same operator configuration. The optional graph_reads string belongs in the
Dashboard settings JSON. It does not configure the SDK YAML scenario map. Restart
the host after changing settings. Use direct or omit the setting to roll back.
No index migration or canonical writes are required to toggle the setting.

### Runtime P3.1

No data conversion is required. Audit and Intent receipts retain their v18
paths and encoding. Comparison is opt-in and ephemeral. It creates no durable
backup or rollback point. Keep the existing P0 recovery and backup procedure.
See [Runtime comparison](Storage-P3.2-Readiness.ru.md).

### Runtime P3.2 (isolated rehearsal)

Use [the group A runbook](Storage-P3.3-Readiness.ru.md) only after stopping
legacy processes and verifying the P0 backup. Retain the operator configuration
and journal outside the Vault. Retry interrupted activation with the same
operator state. Never replace a missing active database with the original
files. Export current data to a new directory before testing v18.

### Runtime P3.3

Use the [reverse migration runbook](Storage-P4-Readiness.ru.md) on an isolated
copy. Retain the external authority and staging directory. P3.2 experiments
that lack a pinned original manifest cannot be downgraded in place. Preserve
both copies and use a verified export on a separate tree. A restored active
copy needs both the database digest and the previous generation digest from
a trusted backup manifest. Do not start v18 while the pointer is returning.

### P4.1 optional semantic cache

No migration, schema change or model selection is automatic. Use one private
local directory per installation. Stop semantic clients and call `purge!`
before moving or deleting a Vault or retiring the cache. Keep this directory
out of sync and backup sets. Rebuild only from current authorized sources.
See [SDK-ADR-044](Storage-Semantic-ADR.ru.md).

### P4.2 hybrid experiment

No schema or default search change. Use `SemanticIndex.for_search` with
explicit current grants. Omit the model to disable semantic retrieval.
To opt in, build separately, request `mode: :hybrid` and check the returned
mode and per-channel sources. Stop readers and purge the derived generation
to retire this experiment. [Rollout checklist](Storage-Transition-Plan.ru.md).

### Offline storage candidate 18.1.0.rc6

`KnowledgeSDK::Storage::Pilot` checks a quiescent Dataset v3, rehearses the
backup, verifies the activated history and snapshots current data again
before returning to legacy writes. Keep Runtime on files during this pilot.
Other configurations require separate procedures. [Operator checklist](Storage-RC-Runbook.ru.md).

[RC5](Storage-RC5-Audit.ru.md) projects eligible nested Notes leaves for
generic validation. The personal_crm worker reuses untyped YAML parse facts
inside one validator instance and still checks the full candidate. It does not migrate
stored data or enable semantic search. Hooks that change the staged writes
after validation now abort. Stage all changes before validation.

[RC6](Storage-RC6-Audit.ru.md) keeps the same storage formats.
A host opting into `KnowledgeSDK::SemanticIndex::GrantSnapshot` must replace
the snapshot returned by the grants callback on every access policy or
content change, including revocation. Editing the input hash has no effect.
Keep snapshots in memory only. They contain authorized text. Use ordinary
grants if the host cannot coordinate snapshot replacement. No GC environment
settings are required for normal operation. See the [independent restore
checklist](Storage-RC6-Operator.ru.md) before considering any pilot.
