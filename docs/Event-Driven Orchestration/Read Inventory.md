# Read-only operational inventory

Dashboard P6 adds three version-1.0.0 typed Gateway reads:
`kg.orchestration.schedules`, `kg.orchestration.jobs` and `kg.notifications.list`.
The first two require `orchestration:read`; notifications require `notification:read`.
They are synchronous, low risk, read_only and approval:none. They grant no power to
run, resume, cancel, enable, replay, acknowledge or edit operational state.

`KnowledgeOrchestration::Inventory` reads preexisting fixed SDK runtime locations
without constructing an Orchestrator, Scheduler, durable manager, notification
writer, Engine, Dataset store or cache. Missing stores are unavailable, existing
empty stores are empty. Reads refuse symlinked runtime components/nonregular files,
malformed JSON, duplicate visible notification identities, more than 10,000 records per source, files over 1 MiB or a combined
16 MiB read budget. A configuration file is limited to 64 KiB/1,000 schedules.
The existing graph/runtime read budget and HTTP response/time limits also apply.
No storage or directories are created to make an empty inventory.

## Trusted configuration and time

The operator explicitly selects a trusted SDK-format schedule YAML file outside
the Vault, using the owner-only external dashboard settings. The selected file
must be regular, owned by the operator, nonsymlinked and mode 0600 (or stricter).
The SDK validates known schema keys and the existing ScheduleDefinition/CronExpression;
it never discovers configuration or executable code in Vault notes. Duplicate IDs,
unknown keys and invalid schedules are refused. Edits to that selected file are
reread/revalidated on subsequent requests; policy/settings/path changes need restart.
The shared ScheduleLoader adds `parse(content)`; ordinary runner `load(path)` and
all scheduling/deduplication semantics remain unchanged.

An optional `execution_timezone` must be the authoritative external runner's IANA
zone. It applies to the selected configuration as a whole and is independent of
the display timezone. No per-schedule timezone or timezone schema migration is
introduced. Core readers accept an injected timezone conversion function and do
not acquire a mandatory web/TZInfo dependency; the companion uses packaged TZInfo.
Without a runner zone, next due is unknown. Worker health and last recorded run
remain null: configuration and runtime job states supply no worker heartbeat or
reliable linkage to a schedule execution.

Next due means the next strictly future minute matching the existing cron
predicate, computed by converting UTC minute instants into the supplied zone.
All five fields match conjunctively, including day-of-month AND day-of-week.
Spring's nonexistent minutes have no match; fall's repeated wall time has distinct
candidate instants. The calculation predicts a cron match, not execution: external
worker state and the runner's unchanged persisted slot deduplication can suppress it.
Search is bounded to 527,040 minutes (366 days) per expression, with an additional
1,000,000 total match-check budget per request. Identical cron expressions share
only per-request calculations. Disabled schedules do not calculate. The Gateway
schedule capability also accepts optional `include_next_due:false` for readiness
probes, returning `not_requested` without scanning minutes. The HTTP schedule route
keeps its accepted filter list and computes next due normally; availability uses
this cheap typed probe instead of calculating next due under its five-second budget. No match within
the window, exhausted computation budget and unknown zone have explicit
`next_due_status` values and a partial limitation. No fabricated run is reported.

## Safe projections

Notifications expose only validated ID/kind/timestamp, source `kg`, a fixed generic
label and `executable:false`. Free-form title/message/source/trace text is private.
Jobs expose ID, workflow symbol, recorded status/progress, created/updated time,
fixed generic outcome and source `kg`. Started/completed time is supplied only by
an existing execution record with matching execution, workflow, event and terminal
status. Created time is never substituted for started time. Arguments, outputs,
exception messages, retry payloads and replay/control handles are absent. The
supported durable states are queued/running/succeeded/failed/cancelled; no invented
retrying state or cross-family status translation is added.

Protected/redacted/restricted records, including nested markers, are omitted before
pagination, filters and source versions. Referenced graph/Capture/Dataset records
must be permitted; restricted references remain omitted from this first inventory
projection even with graph restricted access. Opaque runtime event headers are
kept distinct from canonical graph Event identities. No richer free text is exposed
on the strength of unknown privacy provenance. Public versions depend on permitted
projected metadata, so hidden-only edits do not invalidate visible cursors.

Pages contain 1–100 records (default 25), ordered by descending created/timestamp
then ID for jobs/notifications, ascending ID for schedules. Optional exact status
and kind filters use SDK enums. Cursors retain the shared browser/session/filter/
capability/source-version binding. Source versions omit moving calculation time;
refresh also compares visible next-due values to notice an elapsed cron match.

The Agenda page labels KG sources, unknown worker health, absent calendar, Hermes
and OS adapters, and presents no control actions. Home reads Contacts, Captures,
knowledge changes and a limited notification list independently, linking Finance
and Medical to explicit scope selection. Recorded dates are not appointments.
The optional `/dashboard/overview` composition returns the same four source
families under `widgets`, each with its own envelope/error and two-second child
budget. The browser requests them independently to display ready sources early.
No atomic cross-widget snapshot is promised.

## Refresh and authority

Visible authenticated tabs poll up to 12 current read contexts with at most two
poll requests in flight and a 12-second cycle budget. Intervals are 30 seconds,
then 60/120/300 seconds after failures, with up to 10% jitter. Polls carry
`X-Dashboard-Poll: 1` and do not extend session idle time. Hidden tabs pause and
abort their cycle; filters/navigation/logout abort obsolete reads and generations
suppress late results. Transient errors show a delayed-refresh notice and back off.
A permitted source/next-due change or lost record/cursor context clears previous
results and presents a stale view with a reload action. Narrowed private scopes
cannot retain old results under an apparently current view. There is no disk
report cache, SSE or external connection. Closing the browser neither starts nor
stops the external runner.
