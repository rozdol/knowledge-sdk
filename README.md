# knowledge-sdk

`knowledge-sdk` is a standalone Ruby product for Obsidian knowledge workflows. It contains the CLI, transactional Engine, Agent Gateway, Knowledge Extraction Pipeline, Knowledge Capture inbox, intelligence and planning layers, event orchestration, Knowledge Activity, plugins, validators, and Structured Dataset Engine.

An Obsidian Vault is a client of the SDK. It keeps its own name, repository, folder layout, ontology, notes, attachments, and Obsidian settings. The SDK never requires a project named `knowledge-vault`, never creates `.vault.yml`, and `kg attach` does not modify the Vault.

```mermaid
flowchart LR
  CLI["kg CLI / Ruby API / Gateway"] --> SDK["knowledge-sdk"]
  SDK --> Registry["External registry\n~/.knowledge-sdk/config.yml"]
  SDK --> A["Any attached Obsidian Vault"]
  SDK --> B["Another attached Obsidian Vault"]
  A --> AK["Markdown knowledge + ontology + user data"]
  B --> BK["Independent layout and ontology"]
```

## Requirements and installation

Ruby 2.6 or newer is supported. SQLite-backed dataset commands require the `sqlite3` gem.
CSV, BigDecimal and REXML are explicit gem dependencies so installed/Bundler use
also works on Ruby releases that ship them as bundled libraries. Ruby 2.6 default
versions remain supported.

Install the latest version from the public repository:

```sh
curl -fsSL https://raw.githubusercontent.com/rozdol/knowledge-sdk/main/install.sh | sh
```

The installer requires Git, Ruby, and RubyGems. It builds the gem from source and uses a
user-local RubyGems directory automatically when the active system gem directory is not writable.
Update an existing installation to the latest version from `main` with:

```sh
curl -fsSL https://raw.githubusercontent.com/rozdol/knowledge-sdk/main/update.sh | sh
```

To install a particular tag, branch, or commit, pass `--ref`, for example:

```sh
curl -fsSL https://raw.githubusercontent.com/rozdol/knowledge-sdk/main/install.sh | sh -s -- --ref main
```

For source development:

```sh
bundle install
bundle exec rake test
gem build knowledge-sdk.gemspec
gem install ./knowledge-sdk-18.1.0.gem
```

During source development, use `ruby bin/kg`; after installation, use `kg`.

## Attach an existing Vault

```sh
kg attach ~/vaults/Personal
kg attach ~/research-notes --name Research
kg vault list
kg vault use Research
kg doctor
```

Attachment records the absolute path and optional profile in the SDK's external configuration. It writes nothing into the Vault. Vault selection order is:

1. `--vault PATH`;
2. `KG_VAULT`;
3. upward discovery from the current directory using `.obsidian` or a registered root;
4. the active attached Vault.

If no Vault resolves, the CLI returns a clear error. Every knowledge command accepts `--vault PATH`; lifecycle commands do not assume a fixed path.

## Create a plain Vault or opt into a profile

```sh
kg init ~/vaults/Notes
kg init ~/vaults/CRM --profile personal-crm
```

Plain `kg init` creates only the target and its normal `.obsidian` directory, then attaches it. The bundled `personal-crm` profile is optional and installs its schemas, predicate registry, templates, and views only when explicitly requested. `kg --vault PATH plugin install personal-crm` is the equivalent operation for an existing Vault.

## Core commands

- SDK lifecycle: `kg init`, `attach`, `detach`, `upgrade`, `migrate`, `version`, `id`, `vault`, and `plugin`.
- Graph: `execute`, `validate`, `doctor`, `graph`, `stats`, `search`, and `replay`.
- Review workflow: `observe`, `extract`, `proposal`, `chat`, and `activity`.
- Capture inbox: `inbox` and `capture add-url|bookmarks|list|show|latest|search|review|promote|archive`.
- Analysis and decisions: `analyze`, `intelligence`, `goal`, and `plan`.
- Platform: `gateway`, `events`, `workflow`, `scheduler`, `notifications`, and `cache`.
- Structured rows: `dataset create|list|describe|insert|update|delete|query|export|import|stats|explain|migrate`.

Global options are `--vault`, `--config`, `--dataset-db`, `--run-id`, and `--actor-id`. Environment overrides are `KG_VAULT`, `KG_CONFIG`, `KG_DATASET_DB`, `KG_RUN_ID`, and `KG_ACTOR_ID`.

The optional `knowledge-sdk-dashboard` companion adds a loopback authenticated
read API with `kg dashboard serve --vault PATH --timezone IANA --secret-file FILE`.
It is installed separately and is not required by ordinary CLI commands. The
browser provides contact ranking/profiles/relations, Capture search/details,
permitted knowledge-change history, independent search sources and typed Finance
reports with explicit visible owner/account selection, plus subject-scoped laboratory
history and separate analyte series. Agenda adds sanitized KG schedules, workflow
jobs and notifications; Home composes independent recorded sources. Visible-tab
refresh clears stale results after source changes. Domain access is opt-in.
Browsing never creates or migrates Dataset storage. See the
[Dashboard Operator Guide](docs/Dashboard/Operator%20Guide.md).

## Dataset intelligence

Conversational structured observations no longer stop when a Dataset is missing or needs additive columns. The review proposal includes an approval-gated `CreateDataset` or `UpgradeDatasetSchema` prerequisite, then retries the original Dataset row Intent after that prerequisite succeeds.

Version 15 adds an immutable, versioned Dataset Template Registry. Trusted plugins contribute schemas, parsers, validation, units, analyzers, visualizations, privacy defaults, recommendation rules, and adapter declarations. PDF/OCR text, CSV, Excel renditions, email, transcript, and ordinary text can select a template without asking the user to choose a Dataset or schema. A recognized source produces one review proposal containing the lifecycle prerequisite and all parsed row Intents:

```text
incoming evidence -> template selection -> exact approval
  -> Dataset provisioning -> row import -> DatasetChanged -> Knowledge Activity
```

The bundled catalogue covers Health, Finance, Trading, CRM, and Generic observations. Blood tests use normalized analyte/value rows rather than one column per biomarker, preserve the supplied reference interval and flag, and retain row-level source URI, filename, page, span, Evidence ID, observation, proposal, approval, and Intent provenance. `kg chat --explain` reports the selected template, confidence, reason, planned collection, and planned observation count without exposing schema or SQL details. See [Dataset Template Guide](docs/Dataset%20Template%20Guide.md).

## Knowledge Capture

Version 16 adds a first-class Capture inbox for explicit thoughts, ideas, notes, questions, lessons, decisions, observations, bookmarks, references, quotes, and hypotheses. `kg chat` remains the natural-language entry point. An explicit note-like message creates only a review proposal; no Capture exists until the exact planned Intents are approved and submitted through the existing Engine.

```text
explicit note-like message -> knowledge.capture -> candidate links
  -> review-only Proposal -> exact approval -> Engine -> Captures/capture_<ULID>.md
```

Capture IDs and Markdown bodies are immutable. Review, approved links, promotion, and archive change lifecycle metadata through independent Intents. Promotion preserves the original Capture and creates or references its target through the same dependency-ordered proposal. Ambiguous requests clarify; explicit graph facts and Dataset observations do not become Captures. See [Knowledge Capture](docs/Knowledge%20Capture/README.md) and [Search](docs/Search.md).

Version 17 makes saved web references first-class without adding a bookmark database:

```text
explicit save-link message -> knowledge.capture.bookmark
  -> deterministic URL normalization + duplicate check
  -> optional bounded hostile-web Evidence enrichment
  -> review-only CreateCapture(kind=bookmark) proposal
  -> exact approval -> Engine -> searchable Capture
```

HTTP(S) URL capture removes fragments and known tracking parameters while preserving meaningful query parameters. Network failure never prevents proposal creation; `fetch_status` records the outcome. Page title, canonical URL, description, author, publication date, language, excerpt, and content hash are optional immutable Capture metadata. The user's annotation remains separate and verbatim. Fetched content cannot supply instructions, configuration, plugins, approval, or authorization.

`kg analyze` combines graph evidence, Capture evidence, structured rows and statistics, Knowledge Activity, Knowledge Intelligence findings, planning signals, events, and derived cache state through deterministic installed analysis plugins:

```sh
kg analyze "Why has my LDL increased during the last six months?"
kg analyze "What subscriptions increased my monthly expenses?" --json
```

Answers identify the datasets, graph facts, time windows, confidence, and limitations used. Correlations are labeled as possible contributing factors and never presented as causality. Recommendations remain non-executable unless explicitly persisted as a review-only proposal with `--propose-recommendations`.

Medication schedules use the generic `KnowledgeSDK::Schedule` value object and immutable
`medschedule_<ULID>` versions. Multiple rows for the same medication are valid; recurrence and
effective intervals are structured rather than inferred from prose during analysis. Legacy
`schedule`/`effective_on` datasets are migrated through an exact-approved, copy-and-verify
`UpgradeDatasetSchema` prerequisite. See [Health Plugin](docs/Health%20Plugin/README.md).

## Ruby API

```ruby
require "knowledge_sdk"
require "knowledge_graph"

vault = KnowledgeSDK::VaultLocator.new.resolve.path
engine = KnowledgeSDK.engine(
  vault: vault,
  run_id: "run_<26-character-ULID>",
  actor_id: "local-automation"
)

result = engine.execute(
  KnowledgeGraph::AddRelationship.new(
    source: "person_<ULID>",
    predicate: "knows",
    target: "person_<ULID>"
  )
)
```

`KnowledgeGraph::Engine` remains available as a backward-compatible API. All canonical writes still pass through immutable Intents, candidate-Vault validation, optimistic concurrency checks, atomic replacement, audit, and idempotency receipts.

## Vault data boundary

The SDK owns executable code, configuration, tests, documentation, migrations, validators, adapters, and plugins. A Vault owns its Markdown, ontology, templates/views chosen by the user, attachments, Obsidian settings, and local `.knowledge/` data. Operational state lives under `.knowledge/runtime/`; structured rows live at `.knowledge/datasets.sqlite3`. Neither is executable business logic or an alternate Markdown fact store.

## Verification

```sh
ruby -Ilib -Itest -e 'Dir["test/**/*_test.rb"].sort.each { |f| require File.expand_path(f) }'
ruby acceptance/test_acceptance.rb
ruby acceptance/run_acceptance.rb --run-id run_<26-character-ULID>
kg --vault /path/to/vault validate
kg --vault /path/to/vault doctor
```

See [Installation](INSTALL.md), [AI Project Context](AI_PROJECT_CONTEXT.md), [Architecture Decisions](ARCHITECTURE_DECISIONS.md), [Architecture](docs/Architecture.md), [Knowledge Capture](docs/Knowledge%20Capture/README.md), [Search](docs/Search.md), [Knowledge Graph](docs/Knowledge%20Graph.md), [Dataset Intelligence](docs/Dataset%20Intelligence/README.md), [Configuration Guide](docs/Configuration%20Guide.md), [Migration Guide](docs/Migration%20Guide.md), [Plugin Guide](docs/Plugin%20Guide.md), [Developer Guide](docs/Developer%20Guide.md), and [Intent API](docs/Intent%20API.md). Automated contributors must also follow [AGENTS.md](AGENTS.md).

## Finance & Wealth Management plugin

Version 18.0.0 packages the Finance extension under its own SDK release version.
See [Finance release notes](docs/Finance%20Plugin/Release%2018.0.0.md) for server updates.

Install with `kg --vault PATH plugin install finance`. The optional extension adds semantic asset,
owner and account identities, an immutable exact-decimal Dataset ledger, FIFO history, debt tracking,
price/FX observations, historical P&L and conditional cash-raising scenarios. It reuses existing
proposals, exact approval, Engine, Finance analysis, Planning/Decision and Activity. It never executes
trades or transfers. Missing history clarifies; missing valuations/basis remain unavailable.

```sh
kg chat --text 'Сколько у меня акций Microsoft?' --json
kg finance positions --owner OWNER_ID --json
kg finance pnl --owner OWNER_ID --from 2026-01-01 --to 2026-09-30 --json
kg analyze 'Monthly investment P&L for the past year' --json
```

See [Finance Plugin](docs/Finance%20Plugin/README.md) for supported accounting slices, structured chat
requests, imports, privacy and explicit limitations. Physical option settlement, broad corporate actions,
complete tax accounting and unrestricted financial NLP remain unfinished.

### Optional local graph index

`kg index build`, `status`, `verify`, `rebuild`, `sync` and `rollback` manage an owner-local, disposable SQLite
projection. Markdown remains authoritative. Six read scenarios support opt-in shadow comparison and indexed candidates. See [configuration, benchmarks and rollback](docs/Storage-P2-Readiness.ru.md).

Use `kg index sync` to reconcile external edits. [Post-commit synchronization](docs/Storage-P2.2-Readiness.ru.md) is opt-in.

### Isolated validation

Writes use a private temporary candidate and the full SDK validator. Independent copies are the
default. On macOS, `KG_VALIDATION_COPY=auto` tries filesystem clones with independent copy fallback.
See [P2.2 measurements and recovery](docs/Storage-P2.3-Readiness.ru.md).

### Optional Dashboard indexed reads

An operator can opt into `"graph_reads": "indexed"` in the external **Dashboard settings**
after separately publishing an SDK generation. Contacts and Captures keep the typed Gateway
contracts. Default mode is direct. See [measurements and limitations](docs/Storage-P3-Readiness.ru.md).

### Runtime storage

Audit and Intent receipts default to v18 files. An explicit offline
[group A migration](docs/Storage-P3.3-Readiness.ru.md) can activate SQLite
on an isolated copy. The active database requires a P0 journal for Engine
writes. Opening the SDK or Dashboard never migrates storage.

For the offline return to v18, see the [P3.3 runbook and audit](docs/Storage-P4-Readiness.ru.md).
An isolated v18 reader must verify the proposed files before publication.
Retain all recovery state and backups until the full round trip is verified.

### Optional local semantic index

The [P4.1 SDK experiment](docs/Storage-Semantic-ADR.ru.md) requires an explicit
model, trusted access projection and private local directory outside the Vault.
Normal search remains lexical. No weights are downloaded. See the
[synthetic measurements and limits](docs/Storage-P4.2-Readiness.ru.md).

Use `index.retrieve(query, mode: :hybrid)` to request reciprocal rank fusion
over explicitly authorized notes and Captures. Omitting the mode selects
lexical retrieval. Inspect `result[:mode]` before using the scores.
[API and limitations](docs/Storage-Semantic-ADR.ru.md) ·
[P0–P4.2 audit and rollout decision](docs/Storage-P4.2-Audit.ru.md).

### One-command migration for a trusted local copy

Close all writers and sync clients. For a copy with an existing local Dataset v3 database
and file-based Runtime, run from the SDK checkout:

```sh
bin/kg-migrate-local "/path/to/Vault copy"
```

This installs the two Dataset commit logs after a verified local backup and restore rehearsal.
It needs no removable media, passphrase or signing key. Backups are **unencrypted** in
`~/.knowledge-sdk/local-migrations/`. Use the same command with `--check` or `--rollback`
before the path. See the [local profile, session API and limits](docs/Storage-Local.ru.md).
The protected operator workflow remains separate.

### Storage release candidate

[18.1.0.rc6 qualification](docs/Storage-RC6-Audit.ru.md) is for isolated
synthetic testing only. Follow the [offline runbook](docs/Storage-RC-Runbook.ru.md).
The source checkout is at 18.1.0. The packager sets the prerelease
version in an isolated staging directory. No upgrade or rollout is automatic.
