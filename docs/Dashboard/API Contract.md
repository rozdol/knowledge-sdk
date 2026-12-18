# Dashboard presentation API v1 — P0 contract

Status: accepted design, 2026-10-25; the P1-P6 API/browser subsets are implemented. The `/api/v1` surface is
optional, local, authenticated and canonically read-only. See
[Architecture](Architecture.md) for storage/authentication and
[Dependency Evaluation](Dependency%20Evaluation.md) for compatibility evidence.
Route/capability names marked planned must be registered and tested in their
owning phase before use. Existing Hermes contracts remain compatible.

## Request and result rules

All paths below are relative to `/api/v1`. Data methods are GET. Only session
login/logout use POST, with `application/json`, exact Origin and `X-CSRF-Token`.
There is no generic capability-execution endpoint. Requests never contain Vault
paths, Dataset filenames/table names, SQL, capability selectors/tokens, approval,
actor IDs, or arbitrary frontmatter fields. Unknown or duplicate parameters fail
422. ID parameters use their SDK identity grammar (canonical ULID prefixes where
applicable); schedule/workflow IDs use their existing validated symbolic grammar.
Malformed IDs fail 422 before lookup. URL decoding occurs once; reject encoded
separators/traversal/NUL and invalid UTF-8. Arbitrary attachment reads are excluded.

| Bound | Value |
|---|---|
| Request target / query / headers / login body | 8 KiB / 4 KiB / 16 KiB / 4 KiB |
| Search `q` | 1-200 Unicode characters, <=800 UTF-8 bytes; trim outer whitespace |
| Other user filter strings | <=200 characters and <=800 bytes, IDs <=200 ASCII bytes |
| Page `limit` / cursor | default 25, integer 1-100 / <=2048 opaque ASCII bytes |
| Dated windows | `from` and `to` together, ordered, max 366 calendar days |
| Default windows | Activity/transactions/labs: 30 days ending at configured current date; P&L: current calendar month through `as_of` |
| Search/list/availability deadline | 5s Gateway timeout; at most one source-drift retry within it |
| Detail/top/relations/operational deadline | 10s |
| Finance report/lab series deadline | 30s; no hidden synchronous work beyond it |
| Graph traversal | depth default 1, max 2; max 100 nodes and 200 edges |
| Series | <=1000 returned points per compatible series, <=10 series per response |
| Graph/Capture inputs | <=50,000 Markdown files / 32 MiB; Activity additionally counts consumed audit/events/proposal history |
| Finance lot details | <=200 across one response; exact aggregate accounting uses the complete replay |
| Finance full replay | Existing <=100,000-row service ceiling; never truncate replay input for display |
| Response / evidence / excerpt / detail text | <=1 MiB JSON / 20 references / 500 / 10,000 characters |
| Rate/concurrency | 120 data requests per session/minute, 240 globally/minute, max 4 active data requests |

`as_of` is an ISO date for contact ranking and date-scoped graph views; Finance
accepts a date or offset-bearing RFC3339 instant. Defaults derive once per request
from configured timezone, except Finance UTC accounting dates as described below.
Omitted graph/Finance lifetime history before `as_of` is not limited to a 366-day
replay; the date-window bound limits returned period/query windows only. Do not
default owner/subject when ambiguous. The browser must explicitly select one from
policy-visible scopes. Timestamps use RFC3339 with offset, UTC for computation.
Empty lists are only successful results with no visible matching records.

Every terminal data result uses this envelope (all keys required; nullable fields
are explicit). `data` is a typed object or null; no raw `AgentResponse` escapes.

```json
{
  "contract_version": "1.0.0",
  "request_id": "request_00000000000000000000000001",
  "status": "ok",
  "data": {
    "items": [{"id":"person_00000000000000000000000002","name":"Synthetic Contact","type":"person"}],
    "page": {"returned":1,"next_cursor":null}
  },
  "warnings": [],
  "scope": {"owner_id":null,"subject_id":null,"account_id":null},
  "window": {"from":null,"to":null,"bounds":null,"as_of":"2026-10-25","timezone":"Etc/UTC"},
  "computed_at": "2026-10-25T12:00:00.000000Z",
  "sources": [{"kind":"graph","version":"sv_opaque-example","observed_at":null}],
  "completeness": {"complete":true,"limitations":[]},
  "evidence": [],
  "error": null
}
```

`scope` contains only permitted selected IDs. `window.bounds` is `inclusive_dates`,
`inclusive_instants`, `half_open_instants` or null. Sources identify graph, Captures,
Datasets, audit or runtime with opaque visible-dependency versions, not paths or
raw database/snapshot signatures. `observed_at` is the authoritative source update
time or null. `computed_at` is never substituted for missing source freshness.
Evidence is `{record_id, evidence_id, role, label}` with optional absent keys; at
least one permitted ID is required, with a bounded plain-text label. No local file
URI, source filename/path, raw source span, attachment bytes or unsafe URL. No
preview endpoint exists; an unavailable preview is labeled as such.

| `status` | Meaning |
|---|---|
| `ok` | Supported, complete response within its declared recorded-data coverage |
| `empty` | Supported, successful query; zero visible matches |
| `partial` | Some valid results exist, but documented inputs/coverage are missing; exact affected totals are null |
| `unavailable` | Feature/permission/schema/storage/required scope cannot support this result; `data:null` |
| `stale` | Permitted result exists but an authoritative source/valuation freshness rule is exceeded |
| `error` | Request or computation failed; `data:null` and safe `error` |

Loading is client-only. Precedence for combined conditions: error, unavailable,
partial, stale, empty, ok. A partial result can also contain a `stale_source`
warning. `warnings` and `completeness.limitations` use objects `{code,message}` with
safe bounded messages; no private exception details. For example, an old Dataset
returns HTTP 200 with this relevant envelope fragment (other keys as above):

```json
{
  "status":"unavailable",
  "data":null,
  "warnings":[{"code":"dataset_upgrade_required","message":"Upgrade Dataset storage through the existing administrative workflow, then retry."}],
  "completeness":{"complete":false,"limitations":[{"code":"dataset_upgrade_required","message":"Browsing cannot migrate storage."}]},
  "error":null
}
```

Availability is a feature-level result, not proof of hidden object existence. Do
not return storage/version-specific reasons to a caller without that domain's
base permission. Lists have `items` and `page:{returned,next_cursor}`; no total,
hidden count, or estimated global count. Fixed reports do not paginate accounting
inputs. Bounds reached before a complete graph/series computation produce partial
data and `result_bound_reached`, never a fabricated complete answer. If a report
cannot calculate safely within its input bound, return unavailable and null totals.

## HTTP failures, jobs and pagination

| HTTP | Safe code / behavior |
|---|---|
| 200 | Terminal envelope, including supported empty/unavailable/stale/partial states |
| 202 | Accepted owned read job ticket, not a completed widget envelope |
| 400 | `invalid_request`: malformed JSON, query encoding or framing |
| 401 | `authentication_required`: absent/expired/revoked session or bad login; clear private client state |
| 403 | `request_forbidden`: Host/Origin/CSRF failure or forbidden non-object operation |
| 404 | `not_found`: unknown route, absent/hidden object, another session's job, expired job |
| 405 | `method_not_allowed`, fixed Allow header; no alternate write method |
| 409 | `context_changed`: expired/source-changed cursor or repeated capability drift; restart query |
| 413 / 414 / 431 | `request_too_large`: body / target / headers |
| 415 / 422 | `unsupported_media_type` / `invalid_arguments` |
| 429 | `rate_limited`, Retry-After seconds, no queuing unbounded work |
| 500 / 503 / 504 | `internal_error` / `service_unavailable` / `timeout`; no stack trace or raw exception |

Other than a bare rejection by the HTTP parser, failures use the terminal envelope
with `status:error`, `error:{code,message}`, no data, and incomplete coverage.
Gateway PolicyDenied for an object and CapabilityNotFound map to the same 404 with
identical body shape. Missing permissions for a whole widget yield unavailable
`not_available`. Do not distinguish hidden/absent object IDs through messages,
counts, job polling, cursor contents, or source versions. Do not expose Gateway
telemetry/trace inspection through the browser.

All v1 routes may initially execute synchronously. If a registered asynchronous
read is introduced, it must retain this ticket contract:

```json
{"contract_version":"1.0.0","request_id":"request_00000000000000000000000003","job":{"id":"job_00000000000000000000000004","state":"queued","poll_after_ms":1000}}
```

HTTP 202 includes `Location: /api/v1/jobs/<id>`. GET `/jobs/:id` returns a normal
envelope with `data:{job_id,state,progress,result}`; result is null until completion,
then a complete widget envelope. States are queued/running/succeeded/failed.
Only the creating browser session/authorization epoch can poll. Consult Gateway
`job_status` with that session's unique agent identity; an opaque job ID is not
authority. Limit 20 retained jobs/session, 100/process, 10-minute terminal TTL and
30s execution deadline. Current JobManager is in-memory and unbounded; P1 must add
dashboard-specific bounded admission/expiry without changing default SDK callers.
On logout remove access and discard retained results; already-running read work
can finish under its deadline but cannot publish a result to another session.
Restart loses jobs; the user reruns the read. No cancellation endpoint or durability
promise. Durable automation jobs are a separate route and schema.

Cursors are random 32-byte handles into process memory (max 100/session, 1,000
global, five-minute TTL), not exposed base64 offsets or serialized record payloads.
Bind each to session, authorization epoch, capability ID/version, permitted source
versions, selected scope, normalized filters, stable sort and last key. Validate
all bindings on every page. Unknown/cross-session cursors fail 409 identically;
malformed syntax fails 422. Hidden-only changes cannot alter permitted source
versions. Source/authorization changes discard cursors; do not append a new
snapshot to an old list. Keep cursor metadata/last keys only, not cached graph facts.

Stable ordering: P1 entity search uses existing exact identity signals, filtered
before redirect collapse and limiting, then immutable ID order;
contact lists use normalized name then ID; top uses score descending then ID;
relations breadth-first depth then endpoint ID then edge ID; Captures relevance
descending then captured_at descending then ID (recent: captured_at descending/ID);
Activity created_at descending/ID; transactions effective_at/sequence/event_id
descending; lab rows test_date descending/row_id; series test_date ascending/row_id;
scopes and schedules ID ascending; jobs/notifications timestamp descending/ID.
All ties use the full immutable ID, not filesystem order or locale collation.

## Permissions and capability registration

Planned manifests start at version `1.0.0` (Finance positions/P&L are now `1.1.0`), `effects:read_only`, `approval:none`,
`risk:low`, idempotent, REST-enabled, with strict typed input/output schemas and
Gateway validation/leak guards. Add through the existing SDK registrar, never
attached code. Capability arguments use the table's parameter names, except route
`:id` maps to `entity_id`, `capture_id` or `job_id` as appropriate. `q` maps to
`query`. HTTP `cursor` is resolved server-side to a validated `after` sort key;
it is not passed as SQL. Domain handlers validate the key and perform visible-first
keyset pagination. No frontend filter becomes a natural-language prompt.

Existing base grants: `graph:read`, `intelligence:read`, `capture:read`,
`dataset:read`, `finance:read`. Existing exceptional grants: `graph:private` for
email/phone; `graph:restricted`, `capture:restricted`, `dataset:restricted`,
`finance:restricted`. Finance restricted inclusion requires **all three** graph,
Dataset and Finance restricted grants, plus visibility of every referenced identity.
Clinical restricted rows/subjects require both graph and Dataset restricted grants.
Capture linked identities require their graph permission even with Capture access.

New permission semantics, to register/document with their manifests in the owning
phase: `activity:read` permits safe existing change-history projections (P3);
`health:read` permits typed laboratory rows for visible subjects in addition to
`dataset:read` and `graph:read` (implemented P5); `orchestration:read` permits sanitized configured
KG schedule/job metadata (P6); `notification:read` permits safe informational
notification metadata (P6). `activity:read` is registered in P3 and `health:read` in P5. P6 orchestration:read and notification:read are registered with their typed
read manifests; they grant no operational control authority. No run/cancel/enable/ack/write power is implied.

Optional grants come from the operator settings at startup. The explicit capability
allow-list is exactly the registered data handlers below for enabled features and
existing search/get as needed; it excludes broad analysis, planning, conversational
Finance, all proposals and notify/write handlers. Availability rechecks each
feature's permissions before schema/storage introspection; Home composes only
those permitted handlers. Do not grant broad permissions just to discover absence.

## Route mapping and typed data

### Session, discovery, Home and search (P1; overview composition P6)

| Method/path | Parameters | Gateway mapping / result |
|---|---|---|
| GET `/session` | None | Local auth infrastructure; pre-login `{authenticated:false,csrf_token}` only; authenticated `{authenticated:true,csrf_token,expires_at,display_label,timezone,tzdata_version}`; never paths/secrets/capability tokens/permission dumps |
| POST `/session/login` | JSON `secret` only | Local auth; rotated session response as above; no Gateway write |
| POST `/session/logout` | Empty JSON object | Local auth; revoke; HTTP 200 `{authenticated:false}` |
| GET `/dashboard/availability` | None | P1 companion-registered `kg.dashboard.availability` 1.0.0 (`graph:read`); per-feature `{feature,state,reason}` using discovery + permitted metadata checks |
| GET `/dashboard/overview` | Optional `as_of` | Host composition of mapped handlers; `{widgets:{key:envelope}}`, independent widget errors; no new authority |
| GET `/search` | Required `q`; optional `entity_type`, `limit` | Existing `kg.entities.search` 1.0.0, `graph:read`; query/entity_type/limit, no cursor; bounded graph identity matches |

Search returns only ID/type/name/aliases/record_status and permitted match reasons; no
arbitrary attributes. P1 must filter restricted entities before limiting results.
No search-as-analysis, Dataset provisioning, or raw Markdown fallback. Later Contacts,
Capture and topic/resource search retain independent result states in the UI;
do not present their combined counts as unique cross-source entities. Availability
states: `available`, `empty`, `not_available`, `unsupported`, `upgrade_required`.
`empty` requires a supported visible source; denied features always `not_available`.
The six categories and Home always have UI entries. Calendar/diagnoses/learning
progress/Hermes/OS are explicit unsupported features, not fake empty timelines.

### Contacts, Captures and Activity (P3, implemented)

| GET path | Filters | Capability / required permissions |
|---|---|---|
| `/contacts` | `q` optional, limit, cursor | `kg.contacts.list` / `graph:read` |
| `/contacts/top` | `as_of` | `kg.contacts.top` / `graph:read`, `intelligence:read` |
| `/contacts/:id` | None | `kg.contacts.get` / `graph:read` |
| `/contacts/:id/relations` | `depth`, `as_of` | `kg.contacts.relations` / `graph:read` |
| `/captures` | `q`, `kind`, `status`, `from`, `to`, limit, cursor; q optional | `kg.captures.list` / `capture:read` |
| `/captures/:id` | None | `kg.captures.get` / `capture:read` |
| `/activity` | `q`, `from`, `to`, limit, cursor | `kg.activity.list` / `activity:read`; add graph/Capture/Dataset domain checks per included item |

Contact handlers reuse GraphReader, GraphSnapshot and existing Intelligence feature
calculations over a **visible** snapshot, not new importance metadata. Public
contact fields: id/type/name/aliases/status; emails/phones only with graph:private.
Relations contain permitted node IDs/labels and edge IDs/predicates/direction;
no hidden endpoints, edges or path-derived scores. Partial bounds are explicit.

Freeze top ranking `interaction-v1`: score = 0.6 * `recency_score` + 0.4 *
`interaction_frequency`, using existing feature versions 1.0.0, half-life 90 days
and 365-day frequency window, over visible recorded interactions at `as_of`.
Use existing self identity where explicitly supplied by metadata; do not invent
one. Return up to 10 people, score, formula version, component values, visible
interaction count/latest date and evidence reasons. If there are no interaction
signals, components/score are null and state unavailable; do not claim zero
importance. If fewer than 10 people have signals, return fewer with a limitation.
No health, Finance, private contact fields, or hidden graph degree enters ranking.
Unknown-signal contacts remain accessible in normal lists, ordered by name/ID.

Capture handlers reuse Store and Search token scoring, with typed filters that do
not infer kind/time/status from literal `q` wording. Add a typed read entry point
in that subsystem; preserve conversational `kg.captures.search` 1.0.0 compatibility.
List fields: id/kind/title/status/captured_at, bounded literal-text excerpt,
permitted tags/topics/links. Detail adds a bounded plain-text rendition, safe
bookmark metadata and evidence IDs; no raw Markdown serialization or file paths.
Long text signals `text_truncated`; do not invent full-content availability. Omit
hidden links/labels before relevance computation. Creation time is not occurrence
time. Activity uses the existing projection with read-only Dataset injection and
no disk cache, with only id/type/summary/created_at/source/visible objects and safe
evidence; no undo/restore action, approval details or hidden placeholder counts.
Activity includes permitted supported sources independently, with missing-source
warnings and half-open instant windows. Do not turn it into a personal-events model.

P3 implementation details and bounded coverage:

- Manifests live in `config/agent_platform/manifests/typed-reads.json`; typed read
  models are core SDK handlers registered with the normal Gateway. Their strict
  schemas expose only the documented fields. The HTTP host supplies the configured
  date/window and converts internal keyset `after` arrays to session-owned cursors.
- Contact readiness requires parsed person schema semantics (name plus required
  tier/sensitivity/data_origin), independent of folder/profile detection. Ranking
  and traversal remove structural records with hidden/missing references before
  running the existing Intelligence features and knowledge projection. Detail may
  include `relationship_strength:{version,score,explanation}` from feature 1.0.0
  when Intelligence is permitted; absent signals yield a null score.
- Capture queries use `Search#typed_matches` over policy-projected Captures with
  literal token scoring, independent of conversational filter inference. Wiki links
  become permitted record labels, hidden/unresolved links disappear before scoring,
  and detail is a bounded plain-text rendition. Bookmark metadata includes domain,
  resource type, author, publication date, description, fetch and reading status;
  URL destinations/attachments are not exposed or fetched by P3.
- Activity reuses `Timeline` with `cache:false` and an injected nonmigrating source.
  A narrow KnowledgeExtraction::ProposalReader reuses proposal read formats without
  constructing the proposal writer. It omits redacted/unknown objects and audits referencing hidden records before
  searching, sorting or paging. Summary text is rebuilt from permitted current
  objects and SDK change types; original actor/source/proposal/approval payloads
  are absent. Dataset registration events are supported for visible authorized
  Datasets. Historical Dataset row changes are omitted because current row state
  cannot prove historical privacy; `dataset_row_history_not_projected` marks this
  coverage limit. A denied source or one with no visible Dataset yields only
  `dataset_activity_not_available`, without probing storage or disclosing hidden
  Dataset presence. For a visible Dataset, unavailable storage codes propagate.
- A source scan beyond 50,000 Markdown/runtime files or 32 MiB yields unavailable
  `source_bound_reached`; existing Gateway deadlines still bound parsing/calculation.
  HTTP reads compare permitted dependency versions before/after, retry once within
  the deadline, then report partial/source_changed. Cursors store keys and bindings
  only; logout/expiry discards them. Visible changes yield 409; hidden-only edits
  leave visible versions, rankings and cursors unchanged.
- Activity defaults cover the last 30 configured-zone calendar days through today,
  ending at tomorrow's local midnight. Explicit Capture/Activity windows require
  offset-bearing instants, both endpoints, `[from,to)` and <=366 local calendar
  days. The UI exposes separate window fields; Capture creation is never relabeled
  as personal occurrence. Learning shows graph/resource metadata without progress.
- `activity:read` is opt-in in operator settings; P1's default grants are unchanged.
  A caller also needs each included source's own permission. Missing permissions
  produce unavailable/partial states, never authorization by local-host proximity.

### Finance (P4, implemented)

| GET path | Filters | Capability |
|---|---|---|
| `/finance/scopes` | None | `kg.finance.scopes` |
| `/finance/net-worth` | Required `owner_id`; optional `as_of`, `currency` | `kg.finance.net_worth` |
| `/finance/positions` | Required `owner_id`; optional `account_id`, `asset_id`, `as_of`, limit, cursor | `kg.finance.positions` |
| `/finance/liabilities` | Required `owner_id`; optional `as_of`, `direction` | `kg.finance.liabilities` |
| `/finance/transactions` | Required `owner_id`; optional `account_id`, `asset_id`, `from`, `to`, limit, cursor | `kg.finance.transactions` |
| `/finance/pnl` | Required `owner_id`; optional `account_id`, `asset_id`, `from`, `to`, `as_of`, `period` | `kg.finance.pnl` |

All require existing `finance:read`, `dataset:read`, `graph:read`. Currency is an
existing supported three-letter currency, default EUR for net worth; P&L is native
currency only, with no combined currency parameter. `direction` is receivable or
payable, omitted for both. `period` is total (default) or monthly. Owner/account/
asset IDs must refer to visible, related identities; hidden/absent explicit scopes
return identical 404. Absent required owner returns 422, not inferred consolidation.
Scopes returns visible owners/accounts/assets and their allowed links/currencies,
never account numbers, IBANs, arbitrary identifiers_json or details_json.

Reuse `KnowledgeFinance::Service#networth`, `#holdings`, `#debt_report`, `#pnl`,
`#monthly`, and existing row/projection logic; add typed read handlers rather than
invoke `kg.finance.read`'s conversational parser. Service must receive the read
facade and visible catalog. Filter account-specific positions after **complete**
owner replay; validate that account belongs to owner. Transaction display pagination
does not limit the calculation history. Finance storage unavailable must propagate
as unavailable before Service's missing-Dataset rescue could imply empty balances.

Report data follows existing Finance report semantics/schema, wrapped in the v1
envelope with safe field/evidence projection. Preserve exact decimal strings,
currency/unit/multiplier, source mark/FX timestamps, recorded-history coverage,
missing basis/marks, known subtotal and null unavailable totals. For example:

```json
{"owner_id":"financialowner_00000000000000000000000005","currency":"EUR","net_worth":null,"known_subtotal":"1250.00","coverage":"policy_visible_recorded_history","execution_authorized":false}
```

This fragment illustrates precision/missingness, not a replacement for the existing
Finance report schema. Fiat/native currencies never sum without supported FX;
fees/transfers retain existing accounting meaning. Range dates are inclusive UTC
start/end (`00:00:00` through `23:59:59.999999`), matching Service#timestamp. Instant
endpoints are inclusive as well. Do not reinterpret those dates in browser-local
time. Preserve source price freshness rules (24h for ordinary reports). Physical
settlement, broad corporate actions, tax/business/household P&L and live prices/news
remain unavailable as documented by the Finance subsystem.

P4 implementation contract:

- Six additive manifests in `finance-reads.json` register through the ordinary
  SDK registrar; all are synchronous, read_only, approval:none, low risk. Scopes has
  a 5s deadline; other reads have 30s. The existing conversational read is unchanged
  and remains outside the Dashboard allow-list.
- P7 versions positions and P&L at 1.1.0. Optional FIFO lot details are bounded to
  200 across the response, with `lots_total`/`lots_returned` on truncated arrays and
  `lot_details_bounded` in completeness limitations. Quantity, basis, valuation and
  P&L still use the entire authorized history. Other four manifests remain 1.0.0;
  capability-version cursor binding invalidates older positions/P&L cursors.
- SDK payloads use the shared typed-read `{status,data,limitations,evidence,
  source_version}` contract. Scope data is `{owners,accounts,assets}`, each with
  id/name/type and applicable owner_ids/currency/unit/multiplier/asset_class/owner_kind.
  Scopes are bounded at 1,000 entries per collection. Lists return `{items,page}`;
  positions also return owner_id/as_of/coverage/execution_authorized. Reports retain
  the owning Service shape, including `{months:[report]}` for monthly P&L.
- Dataset registration and all row/contract identity references are authorized
  before replay. Restricted Finance catalogs, registrations and rows require the
  full restricted-grant conjunction. Financial identities with hidden/missing owner,
  underlying, issuer, custodian or loan counterparty references are excluded.
  Unsupported/missing history never becomes an inferred zero balance.
- All reads use the injected nonmigrating Reader in one consistent SQLite read.
  Both trusted Finance column contracts are checked; history is loaded in 10,000-row
  pages under the existing replay ceiling. SQL input paging is independent of
  display pagination. There is no report disk cache or database initialization.
- Transactions include immutable originals and reversals, ordered effective_at,
  sequence, event_id descending. Positions order account_id/asset_id/currency
  ascending. Existing session/filter/capability-version/source-version cursor
  bindings apply. Source versions depend on permitted calculation history and
  catalog terms, so changing page size never limits replay or loses FIFO basis.
- Safe projection uses allow-lists. It omits identifiers/details/row metadata,
  arbitrary source strings, paths, collateral/interest free text and approval
  payloads. Evidence is a bounded opaque reference without dereferencing its bytes.
  Marks retain price/as_of/retrieved_at/quality/freshness, and FX retains rate/as_of.
  Informational Service coverage limitations stay in report data; missing/stale
  inputs additionally produce envelope limitations. Unknown basis/marks retain null.
- HTTP defaults resolve once in the configured timezone, then use Finance's UTC
  inclusive accounting dates. `as_of` never overrides explicit P&L endpoints; a
  period extending past it is rejected. Monthly reports require date-only endpoints
  because Service#monthly is date-scoped. P&L external-flow detail is filtered to
  the selected account/instrument just like its totals.

### Laboratory history (P5)

| GET path | Filters | Capability / permissions |
|---|---|---|
| `/health/labs` | `subject_id`, `panel`, `analyte`, `from`, `to`, limit, cursor; optional `scopes=true` | `kg.health.labs` / `health:read`, `dataset:read`, `graph:read` |
| `/health/labs/series` | Required `subject_id`, `analyte`; optional panel/from/to/unit/specimen/laboratory/method | `kg.health.lab_series` / same grants |

`scopes=true` accepts no other filters and returns only permitted known subject
IDs/labels, enabling explicit selection. Ordinary reads require subject_id. Subjects
come from explicit Dataset ownership or supported explicit row subject metadata;
an unowned ambiguous table returns unavailable `subject_scope_unknown`, not an
inferred person. Existing blood-test schema need not gain a physical subject column.
Use trusted template identity/version/digest or the explicit legacy blood_tests
read layout to recognize compatible definitions. Supported value read types are
REAL/INTEGER/TEXT; the numeric write template is unchanged. Legacy observed_at/marker
map only through that layout. Optional TEXT subject_id/sensitivity/method are
recognized; unknown columns/types/custom schemas remain unsupported. See
[Typed laboratory reads](../Health%20Plugin/Laboratory%20Reads.md) for exact layouts.

Rows retain row/Dataset IDs, test_date (or supported observed_at), panel, analyte,
value, unit, original reference_low/high/text, flag, specimen, laboratory, method
when recorded, and permitted Evidence refs. Reserved source URIs/filenames/spans
stay private. Nonnumeric values stay table text; no numeric coercion or invented
intervals. Series groups by subject/analyte/unit/method/specimen/laboratory with
null method/specimen labeled unknown, never assumed compatible with known values.
No unit conversions except trusted existing supported ones. Bounds on numeric
series require explicit aggregation metadata or partial/raw bounded results; never
silently downsample a clinical signal. Date filters are inclusive date-only, default
to 30 dates through configured-zone today, and are max 366 days apart. History orders date/time/Dataset/row descending;
series returns `series` groups with original `points`, `aggregation: none`,
`returned` and `bounded`. More than ten groups/1,000 points per group is partial,
with explicit limitation codes and no downsampling. Combined source scans over
100,000 rows/50 registrations are unavailable. `labs(scopes:true)` returns
`subjects: [{id,name}]`, also including explicit owners of empty supported Datasets.
Diagnosis and treatment recommendations are unavailable.

### Operational inventory (P6)

| GET path | Filters | Capability / permissions |
|---|---|---|
| `/automation/schedules` | limit, cursor | `kg.orchestration.schedules` / `orchestration:read` |
| `/automation/jobs` | `status`, limit, cursor | `kg.orchestration.jobs` / `orchestration:read` |
| `/notifications` | `kind`, limit, cursor | `kg.notifications.list` / `notification:read` |
| `/jobs/:id` | None | Existing Gateway#job_status using owning session agent; transport infrastructure |

Read only explicitly selected trusted SDK schedule configuration and preexisting
runtime stores. Schedules: id/description/cron/enabled/source=`kg`/execution timezone,
last recorded run and next_due where supported, worker_health=null otherwise.
Jobs: id/workflow/status/progress/created_at/updated_at, plus started_at/completed_at
only when execution history supplies them, generic sanitized outcome,
source=`kg`; no arguments, arbitrary outputs, exception details or replay controls.
`status` accepts queued/running/succeeded/failed/cancelled, the durable manager's
current transitions. Retry details are metadata, not an invented `retrying` state;
do not conflate status enums across job families.
No configuration discovery from Vault text and no scheduler execution on read.

Existing notifications lack reliable entity-level privacy provenance. Default
projection exposes permitted ID/kind/timestamp, generic SDK-generated label and
`executable:false`; it omits free-form title/message/source text. Only expose richer
text in a future compatible handler after proving all referenced records/evidence
are permitted; unknown provenance is not authorization. Durable job summaries use
the same rule. Hidden/protected items are omitted before pagination. Missing store
is unavailable, existing empty store is empty, no store is created to change that.
Hermes and OS jobs are `not_connected`. No fake worker heartbeat, calendar events
or automatic notification acknowledgement. Runtime records cap at 10,000/source,
files at 1 MiB and total reads at 16 MiB; missing/invalid/symlinked sources remain
unavailable. Protected/restricted records and hidden referenced identities are
omitted even from generic summaries. Started/completed times require an exact
existing execution/workflow/event/status join. See
[Read-only operational inventory](../Event-Driven%20Orchestration/Read%20Inventory.md).

Schedules require an explicitly selected owner-only SDK-format file outside the
Vault, with exact known schema keys, no per-schedule timezone and at most 1,000
schedules/64 KiB. The optional authoritative runner IANA zone applies to the whole
configuration. `last_recorded_run` and `worker_health` are null. `next_due` is a
strictly future cron match, not proof of execution; `next_due_status` distinguishes
calculated/disabled/unknown_execution_timezone/no_match_within_366_days/
calculation_bound_reached/not_requested. The Gateway-only optional
include_next_due:false disables calculation for availability probes; the HTTP route
retains its accepted filters and normal calculation. The existing CronExpression predicate is unchanged;
search caps at 527,040 minutes/expression and 1,000,000 checks/request. Unsupported
calculation is partial with next_due_unavailable. Only per-request memoization.
Schedules order by ascending id; jobs/notifications by descending timestamp/id.
The shared 1–100 limit/default 25 and visible-source cursor rules apply.

`/dashboard/overview` returns contacts/captures/activity/notifications under
`data.widgets`, each a complete widget envelope with an independent error and a
two-second child deadline (at most eight seconds total). Optional as_of is an ISO
date for contact signals; other sources retain their own existing window semantics.
The browser requests the same sources independently and renders early results.
No owner/subject is selected implicitly. Polls watch at most 12 read contexts with
two concurrent requests and a 12-second cycle budget. Visible tabs use 30s cadence,
60/120/300s failure backoff and <=10% jitter. Poll headers prevent idle extension.
Changes/409/404 contexts clear old results and show stale reload; transient errors
show delayed refresh. Hidden tabs/filter/navigation/logout abort obsolete reads.
No SSE or disk cache is introduced.

## Contract evolution and handoff gates

P2 adds only package-owned static GET routes: `/`, `/search`, `/agenda`, `/finance`,
`/medical`, `/contacts`, `/memory`, `/learning`, and content-hashed JS/CSS/SVG assets.
They serve a generic shell with no embedded Vault data. Unknown paths remain 404;
API paths never fall back to HTML. Static query strings are rejected, keeping
sensitive filters in transient client memory rather than page history. No new
domain capability, permission, approval or canonical-write route is introduced.
The common widget UI supports all terminal states plus client-only loading and
safe evidence/details, with a five-page bound for future cursor consumers. P1
identity search always has next_cursor:null, so its page controls remain disabled.

Authenticated data responses add `X-Dashboard-Session-Expires-At` (RFC3339 server
expiry). It contains no credentials and lets the browser revalidate session expiry;
it does not grant authority or change idle/absolute TTLs. Revalidation GET /session
does not touch activity. Client logout/expiry clears private DOM and pending reads;
all imported strings use textContent, never executable HTML/Markdown.

P1 exports `optional/dashboard/config/api-response.schema.json` for the common
terminal widget envelope, `settings.schema.json` for operator configuration and
`dashboard.json` for its registered availability capability. Session control
responses are the separate small objects documented above. P1 search remains the
existing bounded exact-identity capability (no cursor), now with visible-first
immutable-ID ordering and private contact/external identity signals requiring
`graph:private`. A reached limit returns partial. Later asynchronous routes must
add a typed result adapter before admitting 202; the current owned-job route returns
metadata with result:null and P1 only admits synchronous read contracts.

P1 supplies auth, availability, search and owned-job infrastructure; P2 supplies the
browser shell; P3 supplies Contacts/Capture/Activity routes and page integration.
P4 supplies typed Finance routes and page integration. P5 supplies typed laboratory
routes and the Medical page. P6 supplies the three typed operational routes, Agenda,
Home composition and bounded visible-tab refresh. Future extensions add their manifests,
permission semantics, typed SDK methods, strict output schemas and fixtures together.
Changes to these accepted design names/semantics require a Progress decision with
updated consumers/tests; a breaking implemented contract requires a version change.

P7 verifies every route mapping, object denial, limit, cursor/session isolation,
hostile content, Dataset nonmutation, privacy-safe aggregates and declared failure
state against synthetic sources. No first-release feature is considered complete
just because its capability ID appears in discovery.

## ADR-001 v1 exception for indexed graph reads

External Dashboard settings v1 accept an optional graph_reads string equal to direct
(default) or indexed. It is not a request argument. Only kg.contacts.list/get/top/relations
and kg.captures.list/get have an indexed deadline of 30 seconds, including the HTTP
consistency loop. The browser allows a two-second transport margin. Home retains
its separate widget deadline. Existing cursor, permissions, source versions and
typed response schemas are unchanged. Indexed proof failure yields unavailable
with null data and not_available. A recovery fence still denies access.
[Resource budgets](ADR-001-Indexed-Reads.md) are independent of direct reads.
