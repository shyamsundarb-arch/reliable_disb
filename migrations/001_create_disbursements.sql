-- Migration 001: Create disbursements table with database-enforced idempotency.
-- Parallel to the EF Core SQL Server migration described in the Phase 1 spec.

CREATE TABLE IF NOT EXISTS disbursements (
    id                      UUID           PRIMARY KEY,
    loan_application_number VARCHAR(64)    NOT NULL,
    tranche_id              VARCHAR(64)    NOT NULL,
    amount                  NUMERIC(18, 2) NOT NULL,
    beneficiary_id          VARCHAR(64)    NOT NULL,
    status                  VARCHAR(32)    NOT NULL,
    created_at              TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ    NOT NULL DEFAULT NOW(),

    -- Domain invariants enforced at the storage boundary:
    CONSTRAINT chk_disbursements_loan_nonempty
        CHECK (LENGTH(BTRIM(loan_application_number)) > 0),
    CONSTRAINT chk_disbursements_tranche_nonempty
        CHECK (LENGTH(BTRIM(tranche_id)) > 0),
    CONSTRAINT chk_disbursements_beneficiary_nonempty
        CHECK (LENGTH(BTRIM(beneficiary_id)) > 0),
    CONSTRAINT chk_disbursements_amount_positive
        CHECK (amount > 0),
    CONSTRAINT chk_disbursements_status_valid
        CHECK (status IN ('Queued', 'Processing', 'Completed', 'Failed')),

    -- Authoritative business idempotency key:
    CONSTRAINT uq_disbursements_loan_tranche
        UNIQUE (loan_application_number, tranche_id)
);

-- Note: PostgreSQL automatically creates a unique B-tree index backing
-- uq_disbursements_loan_tranche on (loan_application_number, tranche_id).
-- Add a status/created_at index only when Phase 2 introduces background workers.
