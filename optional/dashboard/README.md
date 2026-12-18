# knowledge-sdk-dashboard

Optional Ruby 2.6-compatible, authenticated loopback host for the knowledge-sdk
read API. This component depends on the matching core version; ordinary CLI use
does not require it. The browser includes typed Contacts, Captures, Knowledge
Activity and Finance reads, independent search sources and a safe record/source
drawer. Finance requires explicit visible owner selection and opt-in permissions;
it retains exact decimal tables and native-currency monthly charts. Laboratory history and separate raw analyte series require explicit subject selection
and Health, Dataset and graph grants, retaining original units, intervals and
qualitative results. Agenda exposes sanitized KG schedules/jobs/notifications with opt-in permissions,
explicit runner timezone and unknown worker health. Home composes independent
recorded sources; visible-tab polling invalidates changed results without extending
session idle time. P1 authentication,
availability and safe owned-job metadata remain the server boundary.

Build from this directory with `gem build knowledge-sdk-dashboard.gemspec`, after
building/installing the matching core gem. Run the companion tests from the checkout
root with `ruby -Ilib -Ioptional/dashboard/lib -e 'Dir["optional/dashboard/test/*_test.rb"].sort.each { |f| require File.expand_path(f) }'`.
All fixtures are synthetic. Development requires minitest from the core development
environment; tests are not needed by installed users.

Browser tests are development-only: run `npm ci` in this directory, then
`npx playwright install chromium firefox` and `npm test`. Node >=18 is required
only for this tooling; Node 22.13.1 and Playwright 1.56.1 are the P0 pins. The Ruby
fixture must be able to load the optional gems (use GEM_PATH for an isolated install).
The tests cover 1440x900 and 390x844 layouts on Chromium and Firefox with temporary
synthetic Vaults. Generated traces/screenshots go to ignored `output/playwright/`.
Production assets are native JS/CSS/SVG and add no Node or chart runtime dependency.

See the packaged core documentation `docs/Dashboard/Operator Guide.md` for launch,
secret provisioning, same-origin authentication, permission settings, storage
recovery, limits and supported routes. Installation does not publish a service or
modify an attached Vault. There are no canonical write, approval or external-fetch
routes.

Integrated acceptance, offline performance profiles and installed-package smoke
commands are documented in `docs/Dashboard/Verification.md` in the matching core package.
See Progress for measured evidence and open release gates; smoke checks alone do
not certify the release-scale or latest-stable Ruby matrix.

### Experimental indexed Contacts and Captures

After an operator publishes a generation with the same SDK configuration and Vault,
add `"graph_reads": "indexed"` to the external owner-only Dashboard settings JSON
and restart the host. This setting is independent of the SDK graph_reads YAML map.
Missing, stale, oversized or damaged inputs yield unavailable. Run maintenance separately.
Remove this key or set it to `"direct"` and restart to restore the previous behavior.
Never share the index directory between operators. See [ADR-001](../../docs/Dashboard/ADR-001-Indexed-Reads.md).

## Interface language

The dashboard uses Russian for browsers with Russian as their primary language
and English otherwise. Select **Русский** or **English** on the sign-in page
or in the top bar. Switching reloads the current page and clears temporary
searches and filters. The language code stays in the tab's navigation history
across reloads. New visits use the browser preference. No preference is written
to the Vault, localStorage or sessionStorage.

Interface labels and timestamps use the selected language. Record contents,
identifiers, exact financial values and unrecognized source messages retain
their original representation. Use `t()` from `assets/locale.js` for interface
strings only. English is the fallback for missing translations.
