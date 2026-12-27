This is a Blood package (`package.blood` + `.blood` files).
Run `blood guide` for syntax/laws, `blood guide std` for typed stdlib signatures, and `blood guide list` for all topics.
Run `blood check` and `blood test` after edits (both auto-sync disk).

## Phase 1 notes (for reviewers/agents)
- **Run:** `docker compose up -d --wait` then `set -a && source .env && set +a && export BLOOD_CC=/opt/homebrew/opt/llvm@21/bin/clang && blood run` (macOS needs LLVM Clang; Apple clang may fail linking with `_inline-asm`).
- **API:** `POST /api/disbursements`, `GET /api/disbursements/{id}`, `GET /health`. Idempotency key is `(loanApplicationNumber, trancheId)` enforced by PostgreSQL unique constraint (`uq_disbursements_loan_tranche`), INSERT-first + 23505 conflict handling; no in-memory idempotency lock.
- **Simulator UI:** `GET /` (or `/ui`) serves a built-in HTML page that exercises the real API for the Phase 1 checklist (202/200/409/400/404, 20-concurrent burst, 503 simulation, restart check). `POST /api/simulate/db-unavailable` returns the controlled 503 envelope (simulation only; real DB outage covered by integration tests).
- **Tests:** `blood test --skip-tag integration` (unit/API, no DB) and `blood test --tag integration` (live Postgres + HTTP). Full `blood test` runs all.
- **Safety:** no hardcoded credentials; `.env` is gitignored. Do not package `.env`/`.blood/`/build outputs.
