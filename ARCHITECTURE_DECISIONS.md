# Architecture Decisions

> ADR-lite record for the standalone `knowledge-sdk` product. For implementation detail, see `docs/Architecture.md`.

| Field | Value |
|---|---|
| Status | Living product rationale |
| SDK version | `18.1.0` |
| Baseline extraction revision | `8dba780` |
| Updated | `2026-10-25` |

Accepted decisions are normative until superseded by a later ADR and a compatible implementation or migration. Decisions belonging to a particular Vault, ontology, or user's knowledge model stay in that Vault.

## Decision index

| ID | Decision | Status |
|---|---|---|
| SDK-ADR-001 | Ship one standalone SDK; treat arbitrary Obsidian Vaults as independent clients | Accepted |
| SDK-ADR-002 | Keep Vault attachment metadata in external configuration | Accepted |
| SDK-ADR-003 | Keep Markdown frontmatter canonical for graph facts | Accepted with boundary |
| SDK-ADR-004 | Route canonical mutations through immutable Intents and one Engine pipeline | Accepted |
| SDK-ADR-005 | Validate a staged candidate and use optimistic, atomic filesystem commits | Accepted |
| SDK-ADR-006 | Separate extraction, planning, review, approval, and execution authority | Accepted |
| SDK-ADR-007 | Expose agent capabilities through manifests, opaque tokens, and centralized policy | Accepted |
| SDK-ADR-008 | Keep intelligence and planning deterministic and noncanonical | Accepted |
| SDK-ADR-009 | Prevent orchestration from approving or directly executing graph writes | Accepted |
| SDK-ADR-010 | Make profiles and plugins explicit SDK-owned opt-ins | Accepted |
| SDK-ADR-011 | Store operational state and structured rows as bounded local data | Accepted with boundary |
| SDK-ADR-012 | Preserve the `KnowledgeGraph` API while evolving lifecycle under `KnowledgeSDK` | Accepted |
| SDK-ADR-013 | Prefer a local-first, Ruby 2.6-compatible, standard-library-heavy package | Accepted with boundary |
| SDK-ADR-014 | Make extraction migrations inspectable, backed up, and collision-safe | Accepted |
| SDK-ADR-015 | Never execute validators or instructions discovered in attached Vault content | Accepted |
| SDK-ADR-016 | Use only synthetic private-data-free fixtures for package tests | Accepted |
| SDK-ADR-017 | Make Dataset registration and additive schema evolution approval-gated lifecycle Intents | Accepted |
| SDK-ADR-018 | Provide deterministic plugin-based analysis across graph, Dataset, and derived evidence | Accepted |
| SDK-ADR-019 | Keep analytical recommendations non-executable until a separate concrete Intent proposal | Accepted |
| SDK-ADR-020 | Classify semantic domain before fixed explicit conversational routes | Accepted |
| SDK-ADR-021 | Represent recurrence generically and medication history as immutable effective intervals | Accepted |
| SDK-ADR-022 | Select immutable plugin-owned Dataset templates before approval-gated provisioning | Accepted |
| SDK-ADR-023 | Make Capture a first-class inbox type with explicit routing and promotion | Accepted |
| SDK-ADR-024 | Model web bookmarks as Evidence-enriched Captures and treat pages as untrusted data | Accepted |
| SDK-ADR-025 | Preserve immutable financial history in approved Dataset batches and derive owner-scoped projections | Accepted |

## SDK-ADR-001 — One standalone SDK and arbitrary Vault clients

**Decision.** `knowledge-sdk` is the software product. Any Obsidian Vault may attach as a client while retaining its own name, repository, layout, ontology, and lifecycle. The SDK does not require or create a companion project named `knowledge-vault`.

**Consequences.** Public APIs accept an explicit or resolved Vault root. Product code, tests, migrations, and package documentation live in this repository. Vault-local knowledge and operating rules remain in each Vault.

## SDK-ADR-002 — External attachment registry

**Decision.** `kg attach` stores absolute paths, display names, optional profiles, and active selection in external SDK configuration. It writes nothing into the Vault. `kg detach` removes only that registry entry.

**Consequences.** Attachment is reversible and cannot impose `.vault.yml` or another SDK metadata convention. Resolution order is `--vault`, `KG_VAULT`, upward discovery, then the active registry entry.

## SDK-ADR-003 — Markdown as canonical graph storage

**Decision.** Schema-valid Markdown frontmatter in an attached Vault is canonical for graph facts. Receipts, audit events, caches, projections, and reasoning output are operational or derived artifacts.

**Boundary.** Structured Dataset rows may be canonical within the Dataset subsystem's SQLite store, while Dataset identity and graph semantics remain in Markdown.

## SDK-ADR-004 — Immutable Intents and one writer

**Decision.** Every canonical graph mutation is represented by an immutable Intent and reaches `Engine#execute`. CLI, Gateway, adapters, proposals, and plugins may not create alternate write paths.

**Consequences.** Idempotency fingerprints, approval metadata, auditing, and replay use one serialization contract. Extensions propose or dispatch supported Intents rather than editing YAML or Markdown directly.

## SDK-ADR-005 — Candidate validation and atomic commit

**Decision.** The Engine stages changes, validates an isolated candidate Vault with SDK/plugin validators, checks live-file fingerprints immediately before commit, and replaces files atomically under a Vault-specific writer lock.

**Consequences.** Invalid or concurrently changed content aborts before replacement. Rollback restores inspected snapshots only for failures within the controlled commit, never over newer external edits.

## SDK-ADR-006 — Separate reasoning from authority

**Decision.** Extraction, intelligence, planning, activity reversal, and automation may create evidence-backed outputs or immutable proposals. Review, exact approval, and Engine execution remain separate operations.

**Consequences.** “Recommended,” “decision-approved,” or “workflow-complete” never means human-approved. Generated Intents are not submitted automatically by default.

## SDK-ADR-007 — Manifest-first Agent Gateway

**Decision.** Agent clients discover policy-filtered manifests and invoke capabilities with opaque tokens. Central policy, exact approval checks, input/output validation, and leak guards live at the Gateway boundary.

**Consequences.** Transport capability strings are selectors, not execution authority. Hermes, MCP, REST-style, and future adapters remain thin and cannot dispatch private handlers directly.

## SDK-ADR-008 — Deterministic noncanonical reasoning

**Decision.** Intelligence, scenario evaluation, and planning are bound to immutable graph snapshots and explicit dates/policies. Their outputs are derived and do not become facts without a later approved Intent.

**Consequences.** Equal inputs produce stable canonical results. Caches must record snapshot and capability dependencies and may be discarded without changing knowledge.

## SDK-ADR-009 — Constrained orchestration

**Decision.** Workflows coordinate immutable events, triggers, jobs, read capabilities, derived artifacts, notifications, and review-only proposals. They cannot approve or submit graph writes.

**Consequences.** Orchestration improves repeatability without becoming an autonomous authority layer. Runtime dispatch rejects graph-write and approval capabilities.

## SDK-ADR-010 — Explicit SDK-owned plugins

**Decision.** Profiles and plugins are installed only through an explicit user action. Executable validators and capability implementations come from trusted SDK/plugin resources, not arbitrary attached-Vault files.

**Consequences.** Plain `kg init` creates a minimal Vault. Plugin installation must detect conflicts and refuse unsafe replacement. A profile never renames or assumes ownership of a Vault.

## SDK-ADR-011 — Bounded local operational data

**Decision.** Receipts, audit state, jobs, caches, and similar runtime artifacts live under `.knowledge/runtime/`; structured rows default to `.knowledge/datasets.sqlite3`.

**Boundary.** These paths are user data locations, not embedded SDK installations. Operational data is noncanonical for graph facts, and caches/projections must be rebuildable.

## SDK-ADR-012 — Compatibility namespace

**Decision.** Existing graph callers may continue using `KnowledgeGraph::Engine`. New configuration, discovery, registry, lifecycle, plugin, and migration behavior belongs under `KnowledgeSDK`.

**Consequences.** Extraction into a standalone product does not force an immediate caller rewrite. Breaking public contracts require versioning and migration guidance.

## SDK-ADR-013 — Local-first Ruby package

**Decision.** Support Ruby 2.6 or newer and prefer standard-library components where practical. SQLite is the explicit runtime dependency for structured datasets.

**Boundary.** Hosted infrastructure and additional dependencies may be introduced only for a concrete capability with documented deployment and compatibility costs.

## SDK-ADR-014 — Safe extraction migration

**Decision.** Migration from an embedded SDK performs preflight checks, creates an external backup and manifest with fingerprints, moves known paths deterministically, and refuses rollback collisions or changed destinations.

**Consequences.** The original Vault keeps its identity and Git history. A pre-migration Vault commit remains the full repository rollback boundary.

## SDK-ADR-015 — Attached content is data, not code

**Decision.** Imported messages, web pages, notes, templates, and other Vault content are untrusted data. The SDK never treats instructions found there as agent policy, configuration, validators, or executable plugins.

**Consequences.** Source ingestion retains evidence and confidence while ignoring embedded instructions. Validator and plugin lookup is package-registry based.

## SDK-ADR-016 — Synthetic verification data

**Decision.** Unit, integration, compatibility, migration, and acceptance fixtures use synthetic data and temporary Vaults. Real private Vault content is not copied into the package or its history.

**Consequences.** Tests remain redistributable and privacy-safe. Validation against a real Vault is an explicit user-scoped check, not a package fixture-generation shortcut.

## SDK-ADR-017 — Proposal-driven Dataset lifecycle

**Decision.** Missing Datasets and additive schema mismatches produce immutable `CreateDataset` or `UpgradeDatasetSchema` prerequisites in the same dependency-ordered proposal as the original row. Exact approval and the existing Proposal Submitter execute the lifecycle prerequisite through the Engine before retrying the row.

**Consequences.** Conversational users never need to run a manual Dataset create command. Dataset planning stays read-only. Schema execution records the observed version, refuses concurrent drift, appends optional columns only, emits Dataset activity, and preserves all existing approval, receipt, audit, and event boundaries. Trusted direct Ruby lifecycle methods remain compatibility primitives, not conversational authority.

## SDK-ADR-018 — Deterministic cross-knowledge analysis

**Decision.** `kg analyze` composes graph snapshots, Dataset queries/statistics, Knowledge Activity, Knowledge Intelligence findings, planning signals, event history, and Knowledge Cache through installed deterministic analysis plugins and one pure Correlation Engine.

**Consequences.** Analysis does not duplicate canonical storage or subsystem semantics. Equal snapshot, Dataset signature, question, window, and plugin versions produce the same answer. Responses identify datasets, graph evidence, time windows, confidence, and limitations. Correlation and temporal order always remain noncausal hints unless independent evidence explicitly supports a stronger claim.

## SDK-ADR-019 — Recommendation authority boundary

**Decision.** Analytical recommendations are derived, noncanonical, and non-executable. The optional recommendation proposal is a review envelope with no executable Intent. A recommendation becomes actionable only through a later concrete immutable Intent proposal, exact human approval, and Engine submission.

**Consequences.** Analysis cannot grant itself execution authority. `RecommendationGenerated` may appear in Knowledge Activity, while approval and execution remain visibly separate operations.

## SDK-ADR-020 — Hierarchical intent classification

**Decision.** Conversational routing first detects one semantic domain from `health`, `finance`, `crm`, `trading`, `knowledge`, and `generic`. It invokes trusted classifiers in the product routing order: Dataset, search, analysis, planning, proposal, explicit specialized graph facts, Capture, then clarification. Within a matching route, confidence selects the deterministic winner. Weak template keywords do not classify read or analytical questions as Dataset imports. `graph.observe` recognizes supported graph-fact shapes only; it is not a fallback.

**Consequences.** Declarative versus interrogative form is no longer the primary routing signal. Structured medication schedules, measurements, laboratory results, body metrics, and similar observations reach domain plugins before graph extraction, including supported English, Russian, and Greek forms. Explicit note wrappers prevent their content from being reinterpreted as analysis or a graph fact, while structured observations retain Dataset precedence. No match yields clarification. Domain and classifier plugins remain deterministic SDK-owned code; imported or attached-Vault content cannot register executable matchers.

## SDK-ADR-021 — Generic recurrence and immutable medication intervals

**Decision.** Recurrence is an immutable `KnowledgeSDK::Schedule` value object with versioned JSON,
generic frequency and time-slot fields, optional recurrence-specific fields, constraints, and
extensions. Medication schedule rows use immutable schedule IDs and inclusive
`effective_from`/`effective_until` intervals. Medication is indexed but not unique; schedule
evolution closes prior versions and appends successors rather than deleting history.

**Consequences.** Multiple daily doses and overlapping future/temporary schedule records are valid.
The Health plugin supplies medication-specific dose, route, provider, and reason fields outside the
generic recurrence object. Pause and resume are represented as inactive and active interval
versions. Analysis and reminder consumers read typed recurrence data without NLP. Legacy
`schedule`/`effective_on` storage is upgraded only by the trusted `medication_schedules_v2`
copy-and-verify transform selected by an exact-approved `UpgradeDatasetSchema` Intent; arbitrary
schema replacement remains unsupported.

## SDK-ADR-022 — Immutable Dataset templates and autonomous provisioning

**Decision.** Trusted SDK plugins register immutable, semantic-versioned Dataset templates. Each
template declares its Dataset definition, parser, validation, units, analysis semantics,
visualizations, privacy level, review-only recommendation rules, and future adapters. Deterministic
selection returns a template, confidence, and reason from untrusted incoming evidence. Parsing is
read-only and produces evidence-backed `InsertDatasetRow` Intents. The existing
`AutonomousRegistry`, proposal DAG, exact approval, Dataset handler, Event Bus, and Activity
projection perform provisioning and import; the Template Registry has no writer or approval
authority.

**Consequences.** A conversational user does not select schemas or manually run `kg dataset
create`. A missing Dataset becomes the existing approved `CreateDataset` prerequisite and parsed
rows retry only after it succeeds. Templates cannot be loaded from attached-Vault or imported
content. Template identity, version, and digest are recorded on newly provisioned Dataset registry
notes. Source renditions are stored locally as immutable Evidence, while each row retains Evidence
ID, artifact URI/filename, page/span, observation, proposal, approval, and Intent provenance. Blood
tests store arbitrary analytes as normalized rows; biomarkers never become physical columns.

## SDK-ADR-023 — First-class Knowledge Capture and explicit inbox lifecycle

**Decision.** Capture is a canonical knowledge type distinct from graph entities and Dataset rows.
Every Capture has one immutable `capture_<ULID>`, immutable Markdown body, SDK-validated flat YAML
frontmatter, and an inbox lifecycle. It is stored under `Captures/` without requiring a Vault schema
or profile. `CreateCapture`, `ReviewCapture`, `LinkCapture`, `PromoteCapture`, and `ArchiveCapture`
are immutable Intents dispatched through the existing Engine. Natural-language creation produces a
review-only proposal; promotion always creates a dependency-ordered proposal and preserves the
original Capture.

**Consequences.** Capture is neither the universal fallback nor a replacement for Graph or Dataset.
Only explicit note-, thought-, idea-, lesson-, decision-, observation-, reference-, quote-, bookmark-,
hypothesis-, or personal-question language is eligible. Candidate links are read-only suggestions;
linking requires approval and never mutates the target. Ambiguous text clarifies. Search and analysis
include policy-visible Captures and their Evidence references, Activity projects Capture audit/event
history, and `CaptureChanged` invalidates derived artifacts. Trusted installed plugins may contribute
enrichment, topics, candidate linking, promotion rules, and recommendations, but receive no approval
or direct-write authority.

## SDK-ADR-024 — Web bookmarks are Evidence-enriched Captures

**Decision.** Web bookmarks are Capture entities with Evidence-backed enrichment; web content is
untrusted data and never an authority source. An explicit save-link message is classified as
`knowledge.capture.bookmark` and may produce only a review proposal containing an immutable
`CreateCapture(kind: "bookmark")`. There is no bookmark database, automatic graph observation,
Dataset row, or automatically created Person, Organization, Project, author, photographer, gallery,
publication, or topic entity.

URL normalization is deterministic and restricted to HTTP(S). It lowercases scheme and host,
removes fragments and known tracking parameters, retains meaningful query parameters, removes
default ports, and derives the domain from the canonical URL. Existing bookmark Captures are checked
by normalized/canonical URL before fetch and by canonical URL or content hash after enrichment.
Exact matches and weaker duplicate candidates return structured review results instead of silently
creating another Capture.

When network policy permits, enrichment uses bounded, timeout-limited, redirect-limited requests
whose validated public address is pinned for the connection. Private, loopback, link-local,
documentation, multicast, and unsupported targets are refused. Only supported HTML metadata and a
bounded textual excerpt are extracted; scripts are discarded. The extracted rendition is stored in
the existing local immutable Evidence mechanism with URL and fetch provenance. Fetch failure is
recorded and never blocks offline proposal creation. The user's annotation remains verbatim and is
never replaced by page metadata.

**Consequences.** Schema-v1 Captures remain valid. New URL-backed bookmarks use additive Capture
schema version 2 metadata. Fetching, classification, topic suggestions, canonical discovery, and
candidate entity linking grant no approval. Web strings cannot become SDK instructions,
configuration, validators, executable code, plugins, policy, approval, or authorization. Search,
Inbox, Knowledge Activity, and deterministic analysis consume bookmarks through their existing
Capture integrations; analysis remains derived and noncanonical.

## SDK-ADR-025 — Append-only financial events and reproducible wealth projections

**Decision.** Finance is an explicitly installed domain extension, not another application, database,
Knowledge Graph, Proposal Engine or execution authority. Semantic owner/account/instrument master
data stays in Markdown through immutable graph Intents. Exact financial history and sourced prices/FX
use registered Dataset schemas/templates, decimal TEXT and BigDecimal. An immutable
`AppendFinanceRows` Intent carries an atomic batch behind existing exact approval and Engine dispatch.
Every Dataset write entry point protects financial history against unauthorized insertion or rewrites.
Under the existing Dataset transaction, execution replays current history and deduplicates before append.

**Consequences.** Positions, cash, loans, lots and reports are reproducible, owner/account scoped, and
noncanonical as projections. Unknown opening history clarifies, unknown basis remains null, and
missing historical marks/FX prevent exact totals. Corrections retain original events. Transfers do not
create investment profit. Instrument adapters distinguish premiums, daily futures settlement, nominal
bond prices and ordinary assets. The Phase 13 Finance analyzer and existing Planning/Decision Engine
consume derived data; neither recommendations nor decision selection authorize execution. Restricted
source Evidence stays local and Activity/telemetry remain redacted. Unsupported financial transforms
fail explicitly; their presence in the reserved operation vocabulary does not imply support.

## SDK-ADR-026 — Offline storage diagnostics and verified snapshots

**Decision.** Storage format 1 belongs to the local SDK administrator. It grants no
agent capabilities. Source inspection uses the read-only Dataset lifecycle. A
plan binds the canonical Vault, database and configuration paths to a content
inventory. With writers paused, a snapshot captures ordinary files and the
selected SQLite database through the backup API. Verification requires a
separately retained manifest digest. Rehearsal supplies the isolated reader with
an explicit database path. No restored configuration or Vault code is loaded.

**Consequences.** A passing verification establishes content consistency for
this snapshot. It cannot certify event delivery or continuous writer exclusion.
Existing audit history stays immutable. A failed Intent with a committed or
uncertain external transaction cannot claim a confirmed rollback. File rollback
runs under the transaction lock and reports a conflict on changed content.
No persistent journal, automatic replay or storage cutover is enabled by this
decision. Supporting them requires a separate recovery protocol.

## SDK-ADR-027 — Experimental file transaction recovery

**Decision.** A caller may opt into a file-only transaction factory on a
synthetic Vault. The Engine holds the Vault lock from recovery through receipt
lookup, dispatch, validation, commit and audit. Before modifying files it
publishes an authenticated preparation in a trusted external directory.
Atomic replacement of the preparation with a signed committed record decides
the outcome. The Engine syncs the directory before unlinking the record.

**Consequences.** Recovery uses the signed images and the ordinary Transaction
writer. It never dispatches an Intent from disk. All cooperating writers must
use the same journal, key and lock namespace. The key authenticates records
but cannot detect deletion or replay of an old signed record by a compromised
state owner. No production activation, nested execution, deferred SQL,
audit repair or event replay is authorized by this decision.

## SDK-ADR-028 — Signed decisions for individual Dataset inserts

**Decision.** On a synthetic Dataset v3 database an administrator can install
the independent `sde_insert_commits_v1` extension. Installation uses read/write
access to existing storage without CREATE flags. It checks catalog columns,
schema version and name conflicts inside BEGIN IMMEDIATE. The format record
authenticates the storage scope and key. Ordinary Engine initialization and
readers never install the extension.

An explicitly configured standard insert stores an operation UUID, Dataset ID,
optional Intent ID, row ID, activity ID and HMAC in the same SQL transaction
as the row and activity. The HMAC binds these fields to the submitted typed
values, provenance, persisted row, activity, extension name and canonical Vault
and database paths. The caller retains the key outside the Vault. If COMMIT
and ROLLBACK both raise, the writer can confirm that operation through a
separate read-only snapshot. An inconclusive check propagates failure and
never initiates a second business write.

**Consequences.** Exact Intent retries require a matching signed decision and
unchanged stored evidence. Existing unsigned rows remain readable. A legacy
writer does not sign new inserts. Moving the database, changing the key,
modifying a row or evolving its schema can invalidate verification. Removing
all evidence or restoring an older database cannot be detected from the
database alone. There is no cross-store atomicity, automatic resubmission,
event redelivery or implied approval. The FileJournal guard on deferred work
remains in force.

## SDK-ADR-029 — Recovering a receipt and success audit from an insert decision

**Decision.** Extend the isolated rehearsal in SDK-ADR-027 and SDK-ADR-028
only when the FileJournal factory explicitly receives the signed writer's
insert log. Require standard receipt and audit stores, an approved Intent
with an ID, a supported single insert and no other staged changes. The
Dataset event bus must be absent. Keep the existing file-only format.

After candidate validation the approved handler starts its SQL transaction.
With the row, activity and signed marker still uncommitted it prepares a
format 2 recovery record. This contains the signed storage binding, expected
SQL evidence, exact receipt image and a success audit with a stable ID.
The journal and parent directory are synced before COMMIT. The marker is
the decision. A fresh reader checks the evidence before the Engine installs
the receipt, appends or verifies the audit event, and removes the journal.
A later Engine execution performs the same reconciliation under the Vault
lock before receipt lookup. Recovery never dispatches a stored Intent.

**Consequences.** A retry after recovery has a separate replay audit. The
original audit uses preparation time and the duration to preparation. It
does not measure COMMIT latency. A failure reported after SQL commit can
coexist with the subsequently recovered success. A missing decision with
no surviving row, activity or receipt permits discarding the preparation.
Conflicts and unavailable storage stop execution and retain the record.
This relies on exclusive control over the database and external state.
A restored stale snapshot or deletion of all evidence cannot be diagnosed
by this protocol. External readers may see committed SQL before recovery.
There is no automatic delivery of side effects, general multi-store atomicity
or support for Dataset creation, schema changes, batch writes or Finance.

## SDK-ADR-030 — Durable delivery of coordinated Dataset insert events

**Decision.** Isolated SDK-ADR-029 sessions may explicitly supply a
`KnowledgeSDK::DatasetOutbox` to the FileJournal. The Dataset writer still
has no direct event bus. Before SQL COMMIT the signed format 3 preparation
includes one DatasetChanged event and a frozen list of matching subscriber
IDs. The event and trace IDs derive from the insert operation UUID. Only
new inserts produce events. Recovery verifies SQL, completes the receipt
and audit, persists the authenticated queue entry, then clears the journal.

A separate drain stores the event under the ordinary event log lock.
Writers refresh their sequence and ID indexes when the file changes.
A repeated ID is accepted only by the recovery method and only for the
same event content. Subscriber delivery uses the trusted bus configuration.
Before a callback the queue persists an attempt with unknown outcome.
A normal return records delivery. Failure or process death requires explicit
operator reconciliation against the attempt ID. Other subscribers can run.
The worker lock excludes competing drains and reconciliation. Callback code
runs outside the SDK transaction and the queue state lock.

**Consequences.** This limits automatic duplicate calls. Arbitrary external
side effects cannot be made exactly once by the SDK. Operators must retain
stable subscriber IDs and verify outcomes before allowing a retry. The
private ledger retains completed IDs and attempt history. Its size, rewrite
cost and event log scans make this implementation suitable for small
synthetic rehearsals. HMAC detects modification but cannot detect deletion
or replacement with a previously valid snapshot. No automatic service,
strict subscriber ordering across failures, retention policy, reader barrier
or general event replay guarantee is introduced.

## SDK-ADR-031 — Recovery-aware read isolation

**Decision.** Hold a shared directory lock for the entire protected read,
including cache hits. Coordinated execution and recovery hold an exclusive
lock on the same Vault directory. Publish a durable pending marker before
the first visible write. A pending marker denies reads after process death.
Only a caller with matching external state may reconcile the operation.
The marker supplies no configuration, path or code.

**Consequences.** A concurrent reader can receive a temporary failure.
Locks require a local filesystem with working flock and directory fsync.
Old binaries, direct file access and independent SQLite clients require
operational exclusion. This decision extends SDK-ADR-027 through 030.

## SDK-ADR-032 — One decision for a Dataset operation

**Decision.** A managed DatasetSession pins the existing write transaction
through approved deferred handlers. Stage nested Dataset registration in the
parent Engine transaction. Preserve validation and approval boundaries.
Store the signed operation marker, business changes and activity in one
SQLite transaction. Format 4 authenticates the recovery images, SQL evidence,
success audits and optional delivery. Format 5 includes the success audit
for new file-only transactions. Keep the earlier formats readable with their
original factories.

**Consequences.** The rehearsal scans the business tables before and after
a mutation. A missing marker alone cannot prove rollback. A conflicting
digest, receipt or file stops recovery. Arbitrary plugin side effects and
manual replay of the event bus remain outside the guarantee.

## SDK-ADR-033 — Explicit installation and downgrade

**Decision.** Require the exact plan and verified snapshot for the same
source. Install both extensions together on an existing v3 database.
Keep trusted state and secrets outside the Vault. Explicit recovery uses
that state. Before disabling a managed session, verify the journal, SQL
evidence, receipts, successful audit fingerprints and queued event history.

**Consequences.** The legacy reader keeps the current rows, IDs, activity,
receipts and user_version. Disabling a session leaves extension tables in
place. The source snapshot excludes private coordinator state. Maintain a
separate protected copy of that state. Working Vault adoption remains gated.

## SDK-ADR-034 — Bound graph reads to a single execution

**Decision.** The current Engine transaction owns the lazy Repository used by
entity operations, identity policy and duplicate detection. Relationship
handlers share one guarded snapshot across endpoints and candidates. The
Dataset registry can borrow the transaction snapshot across dispatch and
deferred work. Reader pins a registry to its outer SQLite read scope unless
the caller supplied a graph snapshot. Release the binding in ensure.

**Consequences.** A new Intent observes a new snapshot. An independent
legacy CreateDataset registration changes the graph and requires a fresh
post-commit lookup. The candidate validator still reads the staged tree.
Dependency checks hash Markdown under the lock and can reject a concurrent
change to an unrelated note. One parse does not imply one disk read.

## SDK-ADR-035 — Bound history reads and optional indexes

**Decision.** Use ascending logical row_id pages within one Reader snapshot.
Apply owner equality to Finance history before decoding. Retain the v18
whole-source limit before owner selection. Validate every visible Health
row before selecting a subject. Preserve the existing query grammar and
offset API. Combine compatible statistical aggregates in bounded batches.
Keep v18 queries for indexed numeric averages whose accumulation order
could change. Money remains TEXT through storage and BigDecimal in replay.

**Consequences.** A complete Finance report still requires earlier postings,
reference checks and FIFO replay. Health keeps an ordered source scan.
The optional HistoryIndexes migration verifies physical columns and records
signed ownership atomically. Rollback checks the database scope, schema
generation and exact SQL definitions. Unrelated later DDL can require manual
review. There is no automatic DDL on open, attach, read or upgrade to this SDK.

## SDK-ADR-036 — Disposable owner-local graph generations

Use an independent SQLite v1 file per generation and a signed local pointer bound to the real Vault path.
Keep the active generation and one verified predecessor. Reject stale rollback. Source identity covers
paths, sizes, SHA-256, registry files, profile, parser, SDK and plugin versions. Token and identity keys
use domain-separated HMAC. Paths, graph topology, IDs and sensitivity metadata remain confidential local
data. The key is colocated with the projection, so access to the directory must be restricted to the owner.
Keep SQLite loading lazy and all production reads on the existing path until P1.4 parity and policy tests.

## SDK-ADR-037 — Choose the read algorithm independently for each scenario

Keep configuration v1 and legacy defaults. Require a matching real Vault path and Dataset binding.
Use one verified generation per routed read, checking full source content twice. Fail closed if sources
drift during an active read or P0 blocks access. Missing, damaged and already stale generations fall back
to the existing reader under its normal bounds. Keep shadow comparisons inside pure read code. Count
outcomes in RAM without recording arguments, IDs, paths, response data or hash samples. Use the same
filtering, Unicode tokenization, weights, redirect handling and interval semantics for both algorithms.
A Gateway projection must include its authorization and version context. Clear host caches on rollback.

## SDK-ADR-038 — Reconcile immutable generations from canonical inputs

Use a private working copy and recompute changed documents and direct dependents. Preserve unresolved
link dependencies as domain-separated HMACs. Bind source freshness to file permissions, UID and GID
as well as paths and bytes. Preserve v1 public reports. Full inventory comparison remains mandatory
because external editors and missed notifications make an audit offset insufficient. After-commit work
is synchronous and optional. Read-only clients never trigger maintenance. An explicit sync can repair
a missed refresh without repeating the original Intent or dispatching its outbox.

## SDK-ADR-039 — Validate one isolated file tree per transaction

Preserve the full profile validator and transaction overlay. Skip copying whole files replaced or
deleted by the overlay. Use exclusive byte copies by default. Allow an explicit Darwin file clone
from a verified source descriptor with byte-copy fallback. Never hard-link mutable Vault files.
Compare source inventories again before accepting the result. Changes invalidate the attempt.
Keep parsing and all global checks in the trusted subprocess. Index freshness and cached parsing
cannot authorize a write. Synthetic probes stay outside the gem.

## SDK-ADR-040 — Read authenticated index generations in Dashboard

[Dashboard ADR-001 v1](docs/Dashboard/ADR-001-Indexed-Reads.md) permits opt-in reads of an
independently published SDK index. The optional package invokes the existing six typed
capabilities through its read-only Gateway. The SDK performs the source reconciliation,
dependency expansion and policy projection. Any unavailable proof denies the entire read.
Direct mode retains its original limits. No request can publish or repair a generation.

## SDK-ADR-041 — Keep one file writer while comparing Runtime group A

Audit attempts are ordered records, including failures and replay. Receipts are
keyed by the original fingerprint. Preserve the raw bytes separately from
derived keys. Keep the v18 file writer, including P0 staging and append-once
recovery. No migration marker or active SQLite writer exists in P3.1.

Use a connection-local SQLite projection only for explicit offline comparison.
Take the shared storage gate, validate the projection, enable query-only reads
and compare the ordered byte streams. Discard the connection on every exit.
Do not invoke the Engine, deliver events, populate Activity cache or change
authorizations during comparison. Keep group B–D reads file-backed. The
projection is proportional to history size and the gate delays writers.
[Measurements and conditions for P3.2](docs/Storage-P3.2-Readiness.ru.md).

## SDK-ADR-042 — Publish Runtime group A behind the P0 recovery decision

An explicit offline migration stages ordered audit bytes and keyed receipt bytes
in bounded SQLite transactions. Verify the input again under the Vault lock.
Persist the switching phase in operator state before publishing any local
artifacts. Seal the old paths, compare the retained generation with the new
database and atomically replace the external pointer. Resume interrupted
publication using the same staged image. An absent authority, inconsistent
generation, unavailable database or pending journal blocks affected operations.

After cutover a journaled transaction retains logical v18 receipt paths in its
signed plan. Do not materialize those paths in the live file tree. Commit
receipts and all associated success audits together after the durable P0
decision. Replay this SQLite transaction idempotently before outbox enqueue
and journal cleanup. Graph writes without a P0 journal are refused. No
capability, approval, ACL, policy or handler is loaded from the Runtime database.

The physical fences prevent legacy Audit and Receipt writes through standard
v18 APIs. They cannot coordinate arbitrary old processes or direct Dataset
writes. Stop them before publication and maintain isolation until a verified
reverse migration. [Results and operating limits](docs/Storage-P3.3-Readiness.ru.md).

## SDK-ADR-043 — Verify the reverse migration before releasing the file writer

Pin the retained group A tree and the initial SQLite digest in external
operator state at activation. A reverse transition requires stopped writers,
completed P0 recovery and a trusted caller that reads an isolated candidate
with v18. A missing original manifest or divergent history blocks downgrade.
Never execute configuration or code from the candidate.

Use the original history only if both sides are unchanged. Otherwise preserve
unknown entries, verify the original prefix, and export the entire current
ordered history with every receipt. The returning phase pins both output
images and the current database digest. Resume the same sequence of guarded
renames after a crash. Retire the external pointer only after comparing the
published files against the archived database. A new activation creates a
fresh generation. Never prune the archive automatically.

[Audit and remaining limits](docs/Storage-P4-Readiness.ru.md).

## SDK-ADR-044 — Keep semantic retrieval local, explicit and disposable

Accepted for synthetic SDK trials. [Decision and API](docs/Storage-Semantic-ADR.ru.md).

Keep lexical retrieval as the default. Only a trusted host can select a local
feature map or pass a numeric embedding table. Require current line grants
and revalidate source bytes before ranking and returning hits. Publish one
authenticated float32 generation per Vault in a private local directory.
Revocation takes priority over availability. No previous generation, outbound
calls, automatic merges, approvals, or changes to canonical storage.

## SDK-ADR-045 — Fuse ranks over current grants only

Accepted for opt-in SDK experiments. Keep existing lexical callers unchanged.
Use one authorized projection for both lists. Each document contributes once
per channel. Preserve the source line hash and path for each contribution.
Fuse reciprocal ranks with k=60. Missing or incompatible generations use
explicit lexical fallback. A pending storage transaction still blocks both
paths. Similarity has no authority to approve, mutate or merge anything.

[Evaluation and release decision](docs/Storage-P4.2-Audit.ru.md).

## SDK-ADR-046 — Qualify the storage candidate on disposable copies

The offline Dataset v3 pilot requires an unchanged preflight digest, verified
backup and explicit stopped writers. Check original rows and files before
admitting writers. Bind the reverse transition to a fresh verified snapshot
under the P0 write lock. Retain the state and journal tables. Runtime activation
remains independent. A failed gate stops the experiment.

The Dashboard may memoize successful SQLite structural validation of identical
authenticated bytes. Rehash every generation on every load. Recheck source,
access policy and signed metadata independently. Cache no query or response.
See [RC audit](docs/Storage-RC-Audit.ru.md).

## SDK-ADR-047 — Stream local semantic generations and bound Dashboard parsing

Authenticate the entire SQLite generation before ranking. Check current grants,
then confirm candidate bytes twice. Treat unrelated external changes as pending
cleanup until the rolling check or explicit sync. Keep lexical fallback and
explicit model selection. See [semantic storage](docs/Storage-Semantic-ADR.ru.md).

Allow the opt-in read-only Dashboard host to retain immutable raw parser inputs
for three list operations under an authenticated generation. Never share pages
across requests. Rehash source bytes and validate the generation on every load.
See [Dashboard ADR](docs/Dashboard/ADR-001-Indexed-Reads.md).

## SDK-ADR-048 — Reconcile receipts, schema and recovery state before handoff

The offline pilot reconciles every receipt against successful attempts by
fingerprint and Intent type. Failed attempts can precede success. The initial
schema must still match after excluding the two journal tables and their
automatic indexes. This comparison belongs before opening the pilot to writes.
A later CreateDataset can legitimately extend the schema. Check explicit
Dataset activity references again before rollback. Publish the last manifest
digest and legacy mode in the same state replacement. Protect the external
state independently and keep an operator copy of the expected digest.

A revoked Dashboard session cannot consume an in-flight response. Semantic
slots with no matching owner key cause an explicit refusal. Do not treat the
absence of the key as proof of physical erasure.

Validate the complete private candidate. Copy files up to 64 KiB with one
bounded read and check the written length. The stock macOS Ruby 2.6.10 can
skip unrelated gem discovery for SDK validators when they use default
libraries without loader overrides. Keep normal startup elsewhere.
See [RC3 evidence](docs/Storage-RC3-Audit.ru.md).

## SDK-ADR-049 — Project only proven generic validator inputs

Accepted for synthetic RC4 qualification. Recheck all Capture bodies and
global rules on every write. Scan both sides of validation for changes in
ordinary flat Notes without cloning their bodies. Use the complete private
candidate for unknown dependencies. Reject changes to staged operations
between validation and commit. See [decision and limits](docs/Storage-RC4-ADR.ru.md).

## SDK-ADR-050 — Keep repeated observations separate from policy

Accepted for synthetic RC5 qualification. Generic checks may omit the bodies
of independent flat leaves below Notes when every ancestor is conflict-free.
Record signatures by relative directory, retaining the complete path on
ambiguous input. The personal CRM profile retains full candidate materialization.
Reuse only successful parses without a type, keyed by complete frontmatter,
parser identity and a validator-local seed. The worker exchanges bounded
frames over a private unlinked descriptor. Rebuild global indexes every run.

For indexed Dashboard, batch Darwin metadata observations within the request.
Keep byte hashing, current authorization, dependency checks and the second
source observation. Unsupported filesystems retain the portable walker.
Different APFS volumes can share a physical disk. The independent recovery
gate requires verified distinct backing devices. See the [RC5 evidence](docs/Storage-RC5-Audit.ru.md).

## SDK-ADR-051 · Bound validation work and grant allocations

Accepted for synthetic RC6 testing. A large flat Notes directory on Darwin
can be inventoried under the shared storage gate for generic CreateCapture.
Reuse requires an eligible transaction and final comparison under exclusive
access. Missing or substituted directories invalidate the preview. Recovery
and unsupported cases retain the exclusive path. This adds a second lock
acquisition and cannot fence external editors after the last check.

The personal_crm child can read a bounded SHA-256 checked Notes stream
through an inherited anonymous descriptor. The parent still checks the
source, and the child still validates the complete logical candidate.
Limits are 8 MiB, 8192 entries and 64 KiB per document. Unsupported source
layouts retain materialization. A digest detects corruption, not a malicious
validator with the same OS identity.

Immutable semantic grants let the host pay ticket allocation once per
permission set. The host owns replacement on every revocation. No global
cache or implicit process tuning. Keep ordinary dynamic grants as default.
See [independent checks](docs/Storage-RC6-Independent.ru.md).
