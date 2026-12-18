# Dashboard ADR-001 v1 — Read a published SDK generation through Gateway

Accepted for opt-in experiments on 2026-12-17. This amends the disk cache exclusion in Architecture for six typed Contacts and Captures capabilities. The Dashboard owns no derived disk state. An operator may separately publish a private SDK graph index. Only the read-only Gateway may open it. No build, synchronization, repair, rollback or new grants follow from an HTTP request.

Keep direct mode as the default with its 50,000-file and 32 MiB bounds. Pin the mode at host startup. Indexed calls get a separate 30 second ceiling. Authenticate the pointer, check the full generation and reconcile the entire bounded source inventory before selecting any dependencies. Revalidate after projection and on re-entry. Keep immutable inputs within one transport scope bound to Vault, principal, policy, manifest and operation. Never share results across principals. Reuse the current policy projection, ranking, pagination and visible-dependency versions.

Reject incomplete, stale, oversized or untrusted inputs with an opaque unavailable response. Never retry a failed indexed request via an unbounded scan. Switching the operator setting back to direct restores the previous behavior. Stress acceptance requires actual visible Contacts and Captures with verified values. HTTP status alone cannot pass.

## Limits per observation

| Resource | Ceiling |
|---|---:|
| Traversed entries per inventory, before filtering | 100,000 |
| Graph and schema input per inventory | 96 MiB |
| Individual input | 2 MiB |
| Key / signed manifest | 32 bytes / 16 KiB |
| Published SQLite file | 256 MiB |
| Document rows before selection | 80,000 plus one overflow sentinel |
| Parsed documents including transitive dependencies | 25,000 and 32 MiB |
| Indexed HTTP consistency loop | 30 seconds |

The initial inventory hashes every canonical input. Follow-up scans require the
same paths, device, inode, size, mode, owner, group, mtime and ctime, with content
rehashing on coarse ctime. Selected files are independently hash checked during
hydration. The SQLite ceiling bounds file size, not cumulative page traffic.
Checksum, integrity and foreign-key verification are separate reads. Sources
include schema files even when a query returns no items. The same per-pass
bounds apply on retries. The HTTP envelope permits two attempts of two Gateway
invocations. No raw graph or query data are recorded in performance counters.

### RC amendment

SDK-ADR-046 permits a bounded process-local set of eight successful structural
checks keyed by Vault identity, authenticated full-file SHA-256 and SQLite
version. Cache only the success bit. Every load verifies the signature,
sidecars, full checksum, source digest, metadata and user version. Only a
matching success can skip repeat integrity_check and foreign_key_check.
Non-Dashboard verification continues to run both checks. No change to source
or response budgets, projection scope or writer permissions.

### RC2 amendment

Under read_source_cache only, bind immutable raw parser output to the host,
Vault identity, signed generation, full source digest and operation. At most
one entry for each of contacts, captures and top, each limited to 4,096
dependencies and 4 MiB of source bytes. Never reuse report data across requests.
Every load checks the complete inventory and database, then independently
rehashes selected inputs on a hit. Revocation clears the host cache and fences
in-flight insertions. Detail and relation selectors bypass this optimization.
The identical first-page version probe and page within one transport may reuse
a projection under the same authorization, date, snapshot and canonical arguments.
Each Gateway pass still verifies the publication and inventory after projection.
