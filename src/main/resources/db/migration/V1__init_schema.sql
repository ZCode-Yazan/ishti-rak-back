-- =============================================================================
-- isthi-rak: initial schema
-- Flyway location: src/main/resources/db/migration/V1__init_schema.sql
-- Requires PostgreSQL 13+ (gen_random_uuid() is built in, pg_trgm is a trusted extension).
--
-- Money: every amount is stored in USD. Each invoice and payment also stores the
-- exchange rate (L.L per USD) in force when it was created, so L.L totals can be
-- shown without being re-derived later.
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pg_trgm;  -- fast "contains" search on customer names

-- -----------------------------------------------------------------------------
-- Helpers
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Human-readable numbers shown in the app (#23456 subscriber, #76875 invoice).
CREATE SEQUENCE customer_number_seq START 10001;
CREATE SEQUENCE invoice_number_seq  START 10001;

-- -----------------------------------------------------------------------------
-- Operators, users, auth
-- -----------------------------------------------------------------------------
CREATE TABLE operators (
    id          uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    name        varchar(150) NOT NULL,
    created_at  timestamptz  NOT NULL DEFAULT now()
);

CREATE TABLE users (
    id             uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    operator_id    uuid         NOT NULL REFERENCES operators (id),
    username       varchar(64)  NOT NULL,
    password_hash  varchar(255) NOT NULL,
    full_name      varchar(150) NOT NULL,
    role           varchar(20)  NOT NULL DEFAULT 'STAFF'
                                CHECK (role IN ('OWNER', 'STAFF')),
    active         boolean      NOT NULL DEFAULT true,
    created_at     timestamptz  NOT NULL DEFAULT now(),
    updated_at     timestamptz  NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX uq_users_username ON users (lower(username));
CREATE INDEX idx_users_operator ON users (operator_id);

CREATE TABLE refresh_tokens (
    id          uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id     uuid         NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    token_hash  varchar(128) NOT NULL UNIQUE,   -- store a hash, never the raw token
    expires_at  timestamptz  NOT NULL,
    revoked_at  timestamptz,
    created_at  timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX idx_refresh_tokens_user ON refresh_tokens (user_id);

CREATE TABLE operator_settings (
    operator_id                uuid          PRIMARY KEY REFERENCES operators (id) ON DELETE CASCADE,
    exchange_rate_lbp_per_usd  numeric(14,2) NOT NULL CHECK (exchange_rate_lbp_per_usd > 0),
    default_kwh_price_usd      numeric(10,4) NOT NULL DEFAULT 0 CHECK (default_kwh_price_usd >= 0),
    updated_at                 timestamptz   NOT NULL DEFAULT now()
);

-- -----------------------------------------------------------------------------
-- Motors (generators) and subscribers
-- -----------------------------------------------------------------------------
CREATE TABLE motors (
    id           uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    operator_id  uuid         NOT NULL REFERENCES operators (id),
    name         varchar(100) NOT NULL,
    address      varchar(255),
    created_at   timestamptz  NOT NULL DEFAULT now(),
    updated_at   timestamptz  NOT NULL DEFAULT now(),
    UNIQUE (operator_id, name)
);

CREATE TABLE customers (
    id                    uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
    motor_id              uuid          NOT NULL REFERENCES motors (id),
    number                varchar(20)   NOT NULL UNIQUE DEFAULT nextval('customer_number_seq')::text,
    name                  varchar(150)  NOT NULL,
    phone                 varchar(32)   NOT NULL,
    address               varchar(255)  NOT NULL,
    building              varchar(100),
    floor                 varchar(20),
    apartment             varchar(20),
    subscription_type     varchar(20)   NOT NULL
                                        CHECK (subscription_type IN ('METERED', 'FIXED_AMPERE')),
    amperes               int           NOT NULL CHECK (amperes > 0),
    subscription_fee_usd  numeric(12,2) NOT NULL CHECK (subscription_fee_usd >= 0),
    kwh_price_usd         numeric(10,4) NOT NULL DEFAULT 0 CHECK (kwh_price_usd >= 0),
    active                boolean       NOT NULL DEFAULT true,
    created_at            timestamptz   NOT NULL DEFAULT now(),
    updated_at            timestamptz   NOT NULL DEFAULT now(),
    -- A metered subscriber must have a price per kW (assumption: not needed for fixed-ampere).
    CONSTRAINT ck_customers_metered_price
        CHECK (subscription_type <> 'METERED' OR kwh_price_usd > 0)
);
CREATE INDEX idx_customers_motor      ON customers (motor_id, active);
CREATE INDEX idx_customers_name_trgm  ON customers USING gin (name gin_trgm_ops);

-- -----------------------------------------------------------------------------
-- Meter readings and invoices
-- -----------------------------------------------------------------------------
CREATE TABLE meter_readings (
    id                   uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id          uuid          NOT NULL REFERENCES customers (id),
    previous_reading_kw  numeric(14,3) NOT NULL CHECK (previous_reading_kw >= 0),
    current_reading_kw   numeric(14,3) NOT NULL,
    consumption_kw       numeric(14,3) GENERATED ALWAYS AS (current_reading_kw - previous_reading_kw) STORED,
    kwh_price_usd        numeric(10,4) NOT NULL CHECK (kwh_price_usd >= 0),
    reading_date         date          NOT NULL,
    created_by           uuid          REFERENCES users (id),
    created_at           timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT ck_reading_not_decreasing CHECK (current_reading_kw >= previous_reading_kw)
);
CREATE INDEX idx_meter_readings_customer ON meter_readings (customer_id, reading_date DESC);

-- total_usd holds this invoice's OWN charges only (fee + maintenance + energy).
-- previous_balance_usd is a snapshot for display ("رصيد سابق مستحق").
-- Amount due = SUM(total_usd - paid_usd) over the customer's invoices (see view below).
CREATE TABLE invoices (
    id                          uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id                 uuid          NOT NULL REFERENCES customers (id),
    meter_reading_id            uuid          UNIQUE REFERENCES meter_readings (id),  -- NULL for fixed-ampere
    number                      varchar(20)   NOT NULL UNIQUE DEFAULT nextval('invoice_number_seq')::text,
    period                      date          NOT NULL CHECK (extract(day FROM period) = 1),  -- first day of the month
    issue_date                  date          NOT NULL,
    subscription_fee_usd        numeric(12,2) NOT NULL DEFAULT 0 CHECK (subscription_fee_usd >= 0),
    maintenance_charge_usd      numeric(12,2) NOT NULL DEFAULT 0 CHECK (maintenance_charge_usd >= 0),
    consumption_kw              numeric(14,3) NOT NULL DEFAULT 0 CHECK (consumption_kw >= 0),
    kwh_price_usd               numeric(10,4) NOT NULL DEFAULT 0 CHECK (kwh_price_usd >= 0),
    energy_amount_usd           numeric(12,2) NOT NULL DEFAULT 0 CHECK (energy_amount_usd >= 0),
    previous_balance_usd        numeric(12,2) NOT NULL DEFAULT 0 CHECK (previous_balance_usd >= 0),
    total_usd                   numeric(12,2) NOT NULL CHECK (total_usd >= 0),
    paid_usd                    numeric(12,2) NOT NULL DEFAULT 0 CHECK (paid_usd >= 0),
    status                      varchar(10)   NOT NULL DEFAULT 'UNPAID'
                                              CHECK (status IN ('UNPAID', 'PARTIAL', 'PAID')),
    exchange_rate_lbp_per_usd   numeric(14,2) NOT NULL CHECK (exchange_rate_lbp_per_usd > 0),
    created_by                  uuid          REFERENCES users (id),
    created_at                  timestamptz   NOT NULL DEFAULT now(),
    updated_at                  timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT ck_invoice_not_overpaid CHECK (paid_usd <= total_usd)
);
CREATE INDEX idx_invoices_customer_period ON invoices (customer_id, period DESC);
CREATE INDEX idx_invoices_open ON invoices (customer_id) WHERE status <> 'PAID';

-- -----------------------------------------------------------------------------
-- Payments
-- -----------------------------------------------------------------------------
CREATE TABLE payments (
    id                         uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id                uuid          NOT NULL REFERENCES customers (id),
    amount_usd                 numeric(12,2) NOT NULL CHECK (amount_usd > 0),
    payment_date               date          NOT NULL,
    exchange_rate_lbp_per_usd  numeric(14,2) NOT NULL CHECK (exchange_rate_lbp_per_usd > 0),
    note                       varchar(255),
    voided_at                  timestamptz,   -- set instead of deleting; also reverse its allocations
    created_by                 uuid          REFERENCES users (id),
    created_at                 timestamptz   NOT NULL DEFAULT now()
);
CREATE INDEX idx_payments_customer ON payments (customer_id, payment_date DESC);

-- A payment is applied to the oldest unpaid invoices first, so one payment can
-- be split across several invoices.
CREATE TABLE payment_allocations (
    id          uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
    payment_id  uuid          NOT NULL REFERENCES payments (id) ON DELETE CASCADE,
    invoice_id  uuid          NOT NULL REFERENCES invoices (id),
    amount_usd  numeric(12,2) NOT NULL CHECK (amount_usd > 0),
    UNIQUE (payment_id, invoice_id)
);
CREATE INDEX idx_payment_allocations_invoice ON payment_allocations (invoice_id);

-- -----------------------------------------------------------------------------
-- Expenses: shared columns + one detail table per category
-- -----------------------------------------------------------------------------
CREATE TABLE expenses (
    id            uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
    motor_id      uuid          NOT NULL REFERENCES motors (id),
    category      varchar(20)   NOT NULL
                                CHECK (category IN ('FUEL', 'MAINTENANCE', 'EMPLOYEES', 'SPARE_PARTS')),
    expense_date  date          NOT NULL,
    amount_usd    numeric(12,2) NOT NULL CHECK (amount_usd >= 0),
    notes         text,
    created_by    uuid          REFERENCES users (id),
    created_at    timestamptz   NOT NULL DEFAULT now(),
    updated_at    timestamptz   NOT NULL DEFAULT now(),
    UNIQUE (id, category)   -- lets detail tables prove they match the category
);
CREATE INDEX idx_expenses_motor_category_date ON expenses (motor_id, category, expense_date DESC);
CREATE INDEX idx_expenses_motor_date          ON expenses (motor_id, expense_date DESC);

CREATE TABLE fuel_expenses (
    expense_id           uuid          PRIMARY KEY,
    category             varchar(20)   NOT NULL DEFAULT 'FUEL' CHECK (category = 'FUEL'),
    supplier_name        varchar(150)  NOT NULL,
    quantity_liters      numeric(12,2) NOT NULL CHECK (quantity_liters > 0),
    price_per_liter_usd  numeric(10,4) NOT NULL CHECK (price_per_liter_usd >= 0),
    FOREIGN KEY (expense_id, category) REFERENCES expenses (id, category) ON DELETE CASCADE
);

CREATE TABLE maintenance_expenses (
    expense_id        uuid         PRIMARY KEY,
    category          varchar(20)  NOT NULL DEFAULT 'MAINTENANCE' CHECK (category = 'MAINTENANCE'),
    maintenance_type  varchar(20)  NOT NULL
                                   CHECK (maintenance_type IN ('OIL_CHANGE', 'PERIODIC', 'EMERGENCY', 'PART_REPLACEMENT')),
    worker_name       varchar(150),
    FOREIGN KEY (expense_id, category) REFERENCES expenses (id, category) ON DELETE CASCADE
);

CREATE TABLE employee_expenses (
    expense_id     uuid         PRIMARY KEY,
    category       varchar(20)  NOT NULL DEFAULT 'EMPLOYEES' CHECK (category = 'EMPLOYEES'),
    employee_name  varchar(150) NOT NULL,
    payment_type   varchar(10)  NOT NULL
                                CHECK (payment_type IN ('SALARY', 'ADVANCE', 'BONUS', 'FUEL')),
    FOREIGN KEY (expense_id, category) REFERENCES expenses (id, category) ON DELETE CASCADE
);

CREATE TABLE spare_part_expenses (
    expense_id       uuid         PRIMARY KEY,
    category         varchar(20)  NOT NULL DEFAULT 'SPARE_PARTS' CHECK (category = 'SPARE_PARTS'),
    part_name        varchar(150) NOT NULL,
    specialist_name  varchar(150),
    FOREIGN KEY (expense_id, category) REFERENCES expenses (id, category) ON DELETE CASCADE
);

-- -----------------------------------------------------------------------------
-- Convenience view: what each subscriber owes (the pill on the subscribers list)
-- -----------------------------------------------------------------------------
CREATE VIEW customer_balances AS
SELECT c.id                                   AS customer_id,
       COALESCE(SUM(i.total_usd - i.paid_usd), 0) AS balance_usd
FROM customers c
LEFT JOIN invoices i ON i.customer_id = c.id
GROUP BY c.id;

-- -----------------------------------------------------------------------------
-- updated_at triggers
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['users', 'operator_settings', 'motors', 'customers', 'invoices', 'expenses']
    LOOP
        EXECUTE format(
            'CREATE TRIGGER trg_%1$s_updated_at BEFORE UPDATE ON %1$I
             FOR EACH ROW EXECUTE FUNCTION set_updated_at()', t);
    END LOOP;
END $$;
