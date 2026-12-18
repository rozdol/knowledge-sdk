# Dashboard integrated verification

This is a synthetic verification workflow, not release authorization. Dependency
fetching and any separate real-Vault read smoke require operator authorization.
Current measured outcomes and remaining gates are recorded in [Progress](Progress.md).
The accepted sizes and budgets remain in [Architecture](Architecture.md#synthetic-acceptance-and-performance-budgets).

## Integrated acceptance

Run from the checkout with the optional pinned Ruby dependencies already available:

```sh
ruby -Ilib -Ioptional/dashboard/lib -e 'Dir["optional/dashboard/test/*_test.rb"].sort.each { |f| require File.expand_path(f) }'
npm --prefix optional/dashboard test
bundle exec rake test
ruby acceptance/test_acceptance.rb
ruby acceptance/run_acceptance.rb --run-id run_<26-character-ULID> --report-root /tmp/dashboard-acceptance-reports
```

Replace the run ID with a fresh valid ULID. For concurrent runtime checks, pass
a distinct `--work-root /private/tmp/pkg-acceptance-<unique-suffix>` to each
harness: different report roots alone do not isolate its generated Vault. No dependency or browser download is
part of these commands. Set `GEM_PATH` and `PLAYWRIGHT_BROWSERS_PATH` to existing
local installations when needed. Browser tooling is development-only.

`integrated_acceptance_test.rb` combines the implemented domains through the
HTTP/Gateway boundary, warms views before privacy changes, checks every excluded
registry capability against the Dashboard identity, and exercises two independent
instances with overlapping IDs, session cookies and jobs. Existing P1–P6 tests
retain the detailed authentication, DNS rebinding, origin/CSRF, traversal, bounds,
hidden counts, cursor, storage/WAL, decimal, clinical and cron/DST scenarios.
Generic storage versions 0–4 and missing storage are exercised without repair.
Relative and absolute Dataset overrides are browsed using temporary synthetic data.

`browser/integrated.spec.mjs` runs two live loopback processes and independent
browser contexts, then combines Finance, Health, Agenda and Home with explicit
scope selection, evidence redaction and independent failure recovery. The full
matrix is Chromium/Firefox at 1440×900 and 390×844. Imported HTML remains text;
requests stay on the synthetic host. Fixture teardown checks canonical/runtime
bytes and every SQLite table/schema/engine version, including committed WAL data.

`read_snapshot.rb` opens SQLite READONLY/query_only and snapshots `sqlite_master`
and all table rows in one transaction. It deliberately excludes the main DB and
WAL/SHM bytes from file hashes. Files and directory inventories catch additions
and removals; logical equality proves no Dataset mutation. This helper does not
create, migrate, checkpoint or repair storage. Missing-parent assertions remain
separate from existing-storage checks. Performance runners retain only a SHA256 of this
complete logical representation, plus engine version and per-table row counts.
All schema objects and all cell values still participate. WAL, same-count value
edits, reverted values and index/schema changes have explicit digest regressions.
This releases the verification copy before measuring the host instead of making
the host retain a second full database in memory throughout the benchmark.

## Performance matrix

```sh
ruby -Ilib -Ioptional/dashboard/lib optional/dashboard/test/performance/matrix.rb smoke > /tmp/dashboard-smoke.json
ruby -Ilib -Ioptional/dashboard/lib optional/dashboard/test/performance/matrix.rb budget > /tmp/dashboard-budget.json
ruby -Ilib -Ioptional/dashboard/lib optional/dashboard/test/performance/matrix.rb stress > /tmp/dashboard-stress.json
```

Each run creates and removes its own temporary Vault; it accepts only a profile,
never an existing Vault path. RSS collection uses local `ps`. These scripts use no
network or remote assets. Progress and per-cell metrics go to stderr; stdout is the
JSON report. A failed gate exits 1. Fixture/setup errors also exit nonzero and must
not be presented as measurements. The report's `source_budget` retains the
original combined Markdown/runtime inventory for comparison with the earlier
failure; its size is not the input size of every route. Actual graph-only reads
apply the unchanged bound to Markdown; Activity additionally counts the history
it consumes. Full retained approval/receipt history is never pruned for timing.

| Profile | Contacts | Relationships | Captures | Finance events | Lab rows | Notifications |
|---|---:|---:|---:|---:|---:|---:|
| smoke | 10 | 20 | 10 | 100 | 100 | 10 |
| budget | 1,000 | 5,000 | 1,000 | 10,000 | 10,000 | 1,000 |
| stress | 10,000 | 50,000 | 10,000 | 100,000 | 100,000 | 10,000 |

Counts are generated workload counts; three clinical subjects, three Finance
identities, Dataset registrations and one interaction are additional fixture
records. Business values use seed `dashboard-p0-v1` and as-of
`2026-10-25T12:00:00Z`. Transport secrets and infrastructure/provenance IDs remain
random and are never included in metrics. This is a reproducible workload, not a
claim of identical on-disk databases or timing across machines.

Graph construction uses a **test-only** immutable `FixtureBatch`, registered only
on the temporary fixture Engine. Existing entity/relationship/Capture handlers
stage each member; the ordinary Engine validates the complete candidate and
preserves concurrency checks, atomic replacement, receipts, audit and rollback.
A relationship batch pins the unchanged committed repository for setup; distinct
generated endpoint pairs prevent duplicates within that batch. Invalid-member
rollback and replay are tested. No fixture handler ships in the optional gem or
is registered in the product Gateway. Finance uses exact-approved proposals and
the ordinary submitter. Lab setup uses existing synthetic Dataset APIs. All
writers finish before measurement begins.

For each of six routes, the runner creates a fresh ordinary App to avoid carrying
request/login throttles between cells. Production limits are unchanged. It runs
five warmup rounds at the measured concurrency (5/20 warmup requests for 1/4
workers) and 30 samples through Rack and the real
Gateway. JSON retains every sample's HTTP/status/bytes/limitations and reports
median, nearest-rank p95, maximum and process RSS growth. Ordinary budget cells
must return usable success/partial data; stress cells may explicitly refuse bounded
sources. Rate limiting, timeouts, oversized responses and unavailable ordinary
reports fail the budget rather than disappearing from the timing population.

The runner measures server processing, including policy and serialization. It
**does not** measure TCP/browser rendering or prove the overview first-widget/all-
terminal targets. Those remain separate browser-scale release gates, measured with:

```sh
DASHBOARD_PERFORMANCE_PROFILE=budget npm --prefix optional/dashboard test -- --grep "P7 measured"
```

The browser host builds the identical synthetic budget workload. Each project
collects five warmups and 30 samples with production throttles intact; reports in
ignored `output/playwright/p7-performance-*.json` record first usable widget and
all terminal states. Run timing separately from other heavy checks. A smoke pass
cannot substitute for either full workload. There is no report-result cache, latency
threshold change or relaxed source bound in this work.

## Installed packages and runtime gates

Build both packages into a temporary directory, install with `gem install --local`
and `--ignore-dependencies` into an isolated gem directory, using already-installed
pinned dependencies. First check core-only `kg version` and the clear missing-
companion error for `kg dashboard serve`. Then install the companion and copy
`optional/dashboard/test/{installed_smoke,read_snapshot}.rb` to a temporary directory.
Run `installed_smoke.rb` from there with only installed gems on `GEM_PATH` and no
checkout `-I`/`RUBYLIB`. It starts the installed CLI against a temporary synthetic
Vault and tests login, implemented/unavailable APIs, every shell and transitive
hashed asset, the 250 KiB asset budget, sanitized logs and logical nonmutation.
Installed-package browser testing is still a distinct gate from this HTTP smoke.

Repeat the complete checks, local install and web/browser smoke on both supported
minimum Ruby and the current latest stable Ruby. An unavailable latest-stable
runtime is an **open release gate**, not a pass inferred from gem metadata. The
P0 document's observed version is historical; offline work does not verify which
version is currently latest. Upstream dependency/advisory review remains open when
external fetching is prohibited. No tag, gem publication, deployment or real Vault
access follows automatically from these checks.

P7's input optimization keeps bounded immutable graph/Capture snapshots with
SHA256/ctime invalidation and at most eight policy-specific projections, as detailed
in Architecture. All performance runs must disclose this; report-result caching
remains disabled. Finance only reuses complete replay within one immutable read.

The 2026-10-28 authorized upstream review verified Ruby 4.0.9 from ruby-lang.org
and sqlite3 2.9.6 from RubyGems/OSV. OSV returned no listed advisories for the pinned
modern web dependencies or sqlite3 2.9.6 at review time. The legacy sqlite3 1.3.13
minimum-runtime gate is compatibility evidence with the advisory caveat in INSTALL.
No private input was sent in these public metadata queries.

The request-scope regression counts actual Finance replay construction across the
two consistency reads, proves the next HTTP request constructs it again, and
injects a test-only hostile SQLite edit between reads. The changed input hash
must invalidate reuse and revalidate the corrupted contract as unavailable. The
ordinary append-only Dataset guard remains intact; corruption uses only the
synthetic fixture DB, never a real Vault.

Five warmup rounds run at the measured concurrency, explicitly reported as 5 or
20 warmup requests for concurrency 1/4. This warms normal concurrent heap/thread
allocation before RSS growth measurement. The 30 measured samples, all latency/
response/memory thresholds and workload/history are unchanged. Sequential warmups
in earlier diagnostic runs did not establish that concurrent baseline.

## P2.3 usefulness check

Run with the optional dependencies installed. The synthetic performance script constructs
the existing stress profile once and publishes a generation outside the timed requests.
The final two arguments select concurrent sessions and the fixture profile. Each worker
checks visible items. A bounded refusal fails this test. Each JSON line contains timing,
peak process RSS, selected Ruby file calls and traced SQLite statements. Aggregate calls
across a concurrent wave because overlapping verification is shared.

```sh
ruby test/dashboard_parity.rb
ruby -Ilib -Ioptional/dashboard/lib optional/dashboard/test/performance/indexed.rb 5 4 stress
ruby -Ilib -Ioptional/dashboard/lib optional/dashboard/test/performance/indexed.rb 5 1 stress
KG_TEST_INDEXED=1 npm --prefix optional/dashboard test -- dashboard.spec.mjs -g 'P3 contact|P3 Capture'
```

Set KG_BASELINE to the clean v18 checkout before parity testing. Use KG_TEST_INDEXED=1
with installed_smoke.rb for an authenticated installed-package check.
