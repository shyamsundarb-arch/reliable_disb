# Architecture — Reliable Disbursement Processing API (Phase 1)

This document explains the architectural choices, transaction boundaries, concurrency strategy, and trade-offs for Phase 1, built in **Blood (`v0.0.23`)** with **PostgreSQL 16**.

## 1. Project Structure

The codebase is separated by responsibility with explicit effect boundaries enforced by the Blood compiler:

- **`config.blood`** — Parses and validates environment-specific settings (`AppConfig`) strictly from `std.sys.Env`. Missing database credentials fail closed at startup.
- **`domain.blood`** — Pure domain model (`Disbursement`, `DisbursementStatus`, `CreateCommand`, `CreateOutcome`, `StoreError`), exact decimal money parsing/formatting (`decimal.Decimal`), request validation (`parse_create_request`), duplicate classification (`classify_duplicate`), and the `DisbursementStore` **service** interface (analogous to `IDisbursementRepository` in ASP.NET Core).
- **`db.blood`** — Infrastructure adapter: bounded thread-safe PostgreSQL connection pool (`PgPool` backed by `pkg/pool` + `pkg/pg`), advisory-locked SQL migration runner (`run_migrations`), and the `DisbursementStore.Postgres` **layer**.
- **`api.blood`** — Transport-agnostic HTTP handler (`handle_api_request`) that depends only on `DisbursementStore`, `std.sys.Random`, and `std.Log`. Because it holds no direct dependency on `pg` or sockets, all HTTP status mapping and validation paths are tested purely in memory (`api_tests.blood`).
- **`server.blood`** — Multi-threaded HTTP/1.1 server using `pkg/http` (`http.listen_on`, `http.parse_head`, `http.write_response`) with a bounded socket queue and fixed OS worker pool (`std.tasks.PoolTasks`).
- **`main.blood`** — Composition root wiring `log.Stderr`, `std.tasks.PoolTasks`, startup migrations, `PgPool`, graceful `SIGINT`/`SIGTERM` draining, and `serve_until`.

Using Blood's `service`/`layer` effect system guarantees at compile time that pure domain code cannot perform network or filesystem I/O, and that `fork` worker threads cannot share unsynchronized mutable state.

## 2. Where Business Validation Occurs

Validation is layered (defense in depth):

1. **HTTP Framing Boundary (`server.blood`)**: Rejects malformed HTTP heads (`400`), oversized headers (`431`), chunked bodies (`411`), oversized bodies (`413`), and truncated bodies (`400`) before invoking application logic.
2. **Application / Domain Boundary (`domain.blood`)**:
   - `parse_create_request` decodes the JSON object using `std.json.Cursor`.
   - **`amount` is parsed directly from raw JSON bytes** into exact fixed-scale `decimal.Decimal` (`scale = 2`), accepting both JSON numbers (`1250.50`) and decimal strings (`"1250.50"`), never passing through binary floating-point (`f64`).
   - Required string identifiers (`loanApplicationNumber`, `trancheId`, `beneficiaryId`) are trimmed and validated for non-emptiness, max length (`64`), and absence of control characters.
   - Duplicate JSON property keys (`loanApplicationNumber`, `trancheId`, `amount`, `beneficiaryId`) are tracked and rejected with `400 Bad Request` (`validation_failed`) so ambiguous payloads cannot silently overwrite earlier values.
   - `amount` must be strictly `> 0`, have at most 2 fractional digits, and fit within `NUMERIC(18, 2)` (`<= 9999999999999999.99`).
   - `classify_duplicate` checks exact decimal equality (`1000` == `1000.00`) and exact `beneficiaryId` equality.
3. **Database Storage Boundary (`migrations/001_create_disbursements.sql`)**:
   - `NOT NULL`, `VARCHAR(64)`, `NUMERIC(18, 2)`.
   - `CHECK` constraints for non-blank strings, `amount > 0`, and valid status enum values.
   - `UNIQUE (loan_application_number, tranche_id)` (`uq_disbursements_loan_tranche`).

## 3. Transaction Boundaries

Each `POST /api/disbursements` executes with explicit, short-lived PostgreSQL transactions (`db.blood`):

```text
acquire_conn(pool)              -- metadata mutex only; no lock held during TCP I/O
  BEGIN
    INSERT INTO disbursements (id, loan_application_number, tranche_id, amount,
                               beneficiary_id, status, created_at, updated_at)
    VALUES ($1::uuid, $2, $3, $4::numeric(18,2), $5, 'Queued', NOW(), NOW())
    RETURNING ...
  COMMIT                        -- on success -> 202 Accepted

  -- on SQLSTATE 23505 (uq_disbursements_loan_tranche):
  ROLLBACK                      -- clears PostgreSQL aborted-tx state
  SELECT ... FROM disbursements -- outside the failed tx; sees committed winner
  WHERE loan_application_number = $1 AND tranche_id = $2
    -> exact match on amount & beneficiary -> 200 OK (same id)
    -> mismatch on amount or beneficiary   -> 409 Conflict
release_conn(pool, healthy)
```

Key properties:
- No external I/O occurs while a transaction is open.
- **Ambiguous `COMMIT` recovery (`run_insert_transaction` + `reconcile_by_business_key`)**:
  - `INSERT` failures are distinguished from `COMMIT` failures and row-decoding failures.
  - If `COMMIT` fails (connection drop, timeout, or server error during commit), the uncertain connection is **marked unhealthy and discarded** (`healthy = false`) so it is never returned to the pool.
  - Rather than blindly re-issuing `INSERT` or returning a false failure, `reconcile_by_business_key` acquires a fresh healthy connection and queries `(loan_application_number, tranche_id)`. If the commit actually succeeded on PostgreSQL, the existing row is classified via `classify_duplicate` (`200 OK` for identical retry, `409 Conflict` if mismatched). If no row exists, the original `Unavailable`/`Internal` error is returned safely.
- **Connection-pool resilience (`acquire_conn` / `release_conn`)**:
  - Reused idle connections are probed with `check_idle_conn` + `tx_status() == .Idle`; stale or broken connections are closed outside the metadata mutex and transparently replaced.
  - Failed `ROLLBACK` after a constraint violation marks `healthy = false` so the connection is discarded rather than returned in `InTx`/`Failed` state.
- On `23505`, `ROLLBACK` runs before the follow-up `SELECT` because PostgreSQL aborts the entire transaction block after any statement error.
- `GET /api/disbursements/{id}` executes a single parameterized `SELECT` statement (implicit read-committed snapshot, no explicit write transaction).
- Schema migrations run inside per-file `BEGIN ... <sql> ... INSERT INTO schema_migrations ... COMMIT` transactions guarded by `pg_advisory_lock(847291034)`.

## 4. Duplicate Detection & Concurrency Strategy

We deliberately use **INSERT-first** (optimistic insert) rather than SELECT-then-INSERT:

- A pre-check `SELECT` introduces a classic TOCTOU race condition under concurrent requests and doubles database round-trips on the happy path.
- **No in-memory lock coordinates idempotency.** The `PgPool` mutex protects only the idle connection list for nanoseconds during checkout/return — never TCP I/O, never SQL execution, and never business key deduplication.
- When **20 identical HTTP requests arrive simultaneously** (`integration_tests.blood` launches 20 concurrent HTTP clients against the live multi-threaded server backed by PostgreSQL across repeated runs):
  1. 20 HTTP worker threads accept sockets concurrently and execute `create_or_get` with the same `(loan_application_number, tranche_id)` key and no in-memory deduplication.
  2. Each checks out its own `pg.Conn` from the pool (`max_size = 20`) and opens its own PostgreSQL transaction.
  3. All 20 execute `INSERT INTO disbursements ...` concurrently.
  4. PostgreSQL's unique B-tree index backing `uq_disbursements_loan_tranche` serializes insertion of the identical `(loan_application_number, tranche_id)` tuple inside the database engine.
  5. Exactly **1** transaction wins, commits, and returns `202 Accepted` with `id`.
  6. The other **19** receive `SQLSTATE 23505` (`pg.ServerError.is_unique()`), verify `constraint == "uq_disbursements_loan_tranche"`, `ROLLBACK`, `SELECT` the committed winning row, match exact `amount` and `beneficiaryId`, and return `200 OK` with the **same `id`**.
  7. Exactly **1** row exists in PostgreSQL.

## 5. Why a Unique Database Constraint Is Necessary

Application-level checks (including `SELECT` before `INSERT` or in-process `Mutex<Set<Key>>`) fail under:
- Multiple threads hitting the database concurrently without global serialization.
- Multiple API instances behind a load balancer.
- Process restarts and crash-recovery retries.
- Direct writes from operational tooling or future Phase 2 services.

Enforcing uniqueness via `uq_disbursements_loan_tranche` makes correctness an **invariant of the storage engine** rather than an accident of process topology.

## 6. Why PostgreSQL Is Authoritative

PostgreSQL provides:
- ACID transactionality and WAL-backed durability across API restarts and crashes.
- Atomic enforcement of `UNIQUE` and `CHECK` constraints across arbitrary concurrent clients.
- Exact fixed-scale `NUMERIC(18, 2)` storage for financial values.
- Explicit SQLSTATE error codes (`23505`, `08xxx`, `57Pxx`, `53300`) enabling deterministic retry/conflict/availability handling.

The Blood API process is completely stateless with respect to disbursements: stopping and restarting it loses zero data.

## 7. Error Handling Strategy

- All 4xx/5xx responses share a uniform JSON `ErrorResponse` envelope (`code`, `message`, `status`, `errors`).
- `StoreError` separates transport/availability faults (`.Unavailable` -> `503 Service Unavailable`) from unexpected faults (`.Internal` -> `500 Internal Server Error`).
- Raw driver errors, SQL statements, connection strings, passwords, and stack traces are logged strictly server-side via structured `std.Log` fields and **never** returned to clients.

## 8. Phase 1 Limitations

- **No authentication / authorization** or tenant scoping.
- **No `Connection: keep-alive` reuse** (`Connection: close` per request keeps Phase 1 framing simple and deterministic).
- **No HTTP chunked request bodies** (returns `411 Length Required`; clients must send `Content-Length`).
- **No per-statement query timeout** beyond TCP connect/pool checkout timeout (`statement_timeout` is not yet configured per session).
- **No rate limiting, metrics, or distributed tracing** (OTLP/Prometheus deferred).
- **No background worker / outbox** (rows remain in `Queued` status; explicitly out of Phase 1 scope).
- **Single-key conflict comparison** treats exact trimmed `beneficiaryId` and exact scale-2 `amount`; it does not yet include currency (`currency_code`) or caller-supplied `Idempotency-Key` header.
- **In-process HTTP server** is plain HTTP/1.1; TLS is expected to be terminated at a reverse proxy/ingress.

## 9. Changes Before Production Deployment

1. **AuthN/AuthZ & TLS:** Terminate TLS 1.3 at an ingress/reverse proxy; require mTLS or OAuth2/JWT with scoped permissions.
2. **PostgreSQL Hardening:** Enable `sslmode=verify-full`, set `statement_timeout`, `idle_in_transaction_session_timeout`, and `lock_timeout`; run migrations as a separate CI/CD job with a privileged role distinct from the runtime least-privilege app role.
3. **Observability:** Emit JSONL logs to log aggregation, export Prometheus metrics (request latency, `202`/`200`/`409`/`503` counts, pool saturation), and propagate W3C `traceparent` / OpenTelemetry traces.
4. **Domain Completeness:** Add `currency` (`CHAR(3)` ISO-4217), audit trail / state-transition history table, and an `outbox_events` table for Phase 2 background dispatch.
5. **Resilience:** Support HTTP keep-alive with idle timeouts, circuit breaking / load shedding, and automated backups with point-in-time recovery (PITR).
6. **Runtime Maturity:** Re-evaluate Blood's pre-1.0 production readiness and crypto/TLS audits before deploying financial workloads.

---

## Architecture Decision Records

### ADR-001: Database-Enforced Idempotency

- **Status:** Accepted (Phase 1)
- **Context:** Duplicate disbursement requests can arrive concurrently from retries, network timeouts, or multi-instance load balancers. An in-memory lock or `SELECT`-before-`INSERT` check cannot guarantee uniqueness across restarts or multiple instances and invites race conditions.
- **Decision:** Enforce the business idempotency key `(loan_application_number, tranche_id)` with a PostgreSQL `UNIQUE` constraint (`uq_disbursements_loan_tranche`). Use an optimistic `INSERT`-first transaction and handle `SQLSTATE 23505` explicitly by rolling back and fetching the committed winning row.
- **Consequences:**
  - *Positive:* Guarantees exactly one persisted row under arbitrary concurrency and horizontal scaling; optimal single round-trip on the happy path; survives process crashes.
  - *Negative:* Requires explicit `ROLLBACK` + follow-up `SELECT` on conflict (two round-trips on duplicates) and relies on the database staying on the write path.

### ADR-002: API Response Behaviour for Duplicate Requests

- **Status:** Accepted (Phase 1)
- **Context:** Clients retrying a `POST /api/disbursements` request need to distinguish between a newly accepted operation, a safe idempotent replay of an identical request, and a conflicting reuse of the same loan/tranche key with altered financial parameters.
- **Decision:**
  - Return **`202 Accepted`** with `Location: /api/disbursements/{id}` and `statusUrl` when a new operation is persisted.
  - Return **`200 OK`** with the same `Location: /api/disbursements/{id}` header, `id`, and current persisted state when an identical retry arrives (`amount` equal at scale 2 and identical `beneficiaryId`).
  - Return **`409 Conflict`** with a structured `ErrorResponse` identifying the conflicting field (`amount` or `beneficiaryId`) when the same `(loanApplicationNumber, trancheId)` is submitted with different parameters (no `Location` header).
  - Return **`400 Bad Request`**, **`404 Not Found`**, and **`503 Service Unavailable`** with structured `ErrorResponse` bodies and no `Location` header.
- **Consequences:**
  - *Positive:* Safe retries are idempotent and non-destructive; clients immediately learn whether they created a new operation (`202`) or replayed an existing one (`200`); accidental double-disbursement with tampered amounts/beneficiaries fails loudly (`409`).
  - *Negative:* Callers must treat both `200` and `202` as success when submitting disbursements.
