# TODO

Open items:

* Improve persisted single-write throughput for `counter.increment`.
  Current 10M-key scalability checks show that WAL-on, fsync-off single
  increments are WAL-bound at about 34k ops/sec while batched writes still
  exceed 1M items/sec. Keep the WAL-before-Cluster invariant while exploring:
  * collapsing the fast increment batcher and WAL writer into one persisted
    mutation worker after profiling the current queues and lock contention. A
    simple direct-collapse attempt regressed the local TCP profile.

Completed:

* v2-only protocol enforcement for client requests and WAL replay.
* Single-parse command dispatch for v2 payloads.
* Fast paths for simple `counter.sum` and `counter.increment`.
* Per-series coordination for hot point operations.
* Specialized UInt64 responses for point reads/writes.
* Synchronous WAL writer batching and flush-ack increment batching.
* Direct WAL append path for batched fast increments without per-entry
  `Directive` allocation or WAL JSON string allocation.
* Bulk WAL offset bookkeeping for appended groups.
* Group commit profiles with non-zero `wal_batch_wait_microseconds`.
* Client-side micro-batching guidance for high-volume usage events.
