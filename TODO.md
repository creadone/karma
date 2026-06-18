# TODO

Open items:

* No active implementation item. Revisit persisted single-write throughput only
  with new profiler evidence or a production-like workload that differs from
  the current TCP profile.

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
* Fast increment pipeline profiling. Local TCP profiles showed negligible
  `LSN_MUTEX` and series-lock wait, negligible WAL channel-send wait, and no
  evidence that collapsing the fast increment batcher into the WAL writer would
  improve the hot path. A simple direct-collapse attempt regressed the local TCP
  profile.
