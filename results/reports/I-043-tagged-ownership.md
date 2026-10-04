# I-043 — tagged D-cache CPU response ownership

**Scope: cache CPU correlation prerequisite, not completed physical LSU scaling
or full-core memory concurrency.** Default cache-path outstanding capacity remains
one; a future genuine LSU pool may bind a larger capacity within the ID space.
The external memory/line-bridge contract remains ID-less and one outstanding.

The inner D-cache carries accepted request id/epoch through hit responses,
miss/coalesced waiters and fault responses. A younger hit may return before an
older miss without being applied to the older consumer. The cache-path owner
records capture accepted cache/bypass mode, hold response payload/selection under
backpressure, and exclude duplicate live IDs.

Cancellation is DRAIN_KILLED, not free-on-flush: the actual old response retains
its original id/epoch and drains through the existing CPU handshake. A killed
consumer ignores architectural application, but consuming the response releases
the endpoint/owner. An ID cannot be reused while an old response remains owned.
Ordinary stores and serialized device/atomic/bypass classes retain ordered,
exactly-once side effects. CBO, invalidation and flush drain every live owner and
bridge beat. I-cache MSHR identity behavior and public Core cache-path ports are
unchanged.

Parent clean p1 `cache.tagged_ownership` PASS: 935 checks. Consumer buffers
exercise older-miss/younger-hit data and faults, coalesced waiters, held responses
while mode changes, killed-ID reuse with repeated/changed epochs, flush/drain,
ordered partial-store bytes, device/AMO/PBMT admission, CBO zero completion and
invalidation. Responses are applied to destination buffers before their expected
bytes/faults are checked; this is not an ID wire echo.

All five clean controls differ from shipping, exit 1 and name consumer failures:

| Control | First failed behavior |
|---|---|
| Wrong response ID | Completed destination contains another request's bytes/fault |
| Collapse owner selection | Completed destination contains another request's bytes/fault |
| Free owner on kill | Reused consumer receives stale bytes/fault |
| Early younger store | Younger store completes before the older store |
| Early serialized access | Memory side effect occurs before consumer drain |

Actual `-D` build commands, hashes, exits, result JSON and logs are retained in
`results/controls/cache_ownership/p1/`. Existing p1 coalescer boundaries and p0
MSHR/refill-eviction-fault cases also PASS after the private interface cutover.

The future pool must keep one reservation per hart, capture per-load forwarding
at issue, correlate load-queue responses by full identities, preserve authorized
store drain and aggregate fence idleness. Those are separate remaining work;
this feature does not advertise LSU count2, H, RVA23 or a performance gain.
