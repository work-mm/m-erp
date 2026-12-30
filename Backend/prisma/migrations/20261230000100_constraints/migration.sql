-- Martini ERP: constraints, indexes, triggers, audit partitioning, RLS and grants.
-- Runs after the init migration, as martini_migration. Foundation of an EMPTY database only.

-- ============ 0. Safety guard ============
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM audit_logs) THEN
    RAISE EXCEPTION 'audit_logs is not empty: this migration is for an empty database only';
  END IF;
END $$;

-- ============ 1. CHECK constraints ============
ALTER TABLE users ADD CONSTRAINT ck_users_failed_login CHECK (failed_login_count >= 0);

ALTER TABLE employees
  ADD CONSTRAINT ck_employees_dates CHECK (termination_date IS NULL OR hire_date IS NULL OR termination_date >= hire_date),
  ADD CONSTRAINT ck_employees_terminated_has_date CHECK (employment_status <> 'TERMINATED' OR termination_date IS NOT NULL),
  ADD CONSTRAINT ck_employees_not_own_manager CHECK (manager_id IS NULL OR manager_id <> id);

ALTER TABLE departments ADD CONSTRAINT ck_departments_not_own_parent CHECK (parent_id IS NULL OR parent_id <> id);

ALTER TABLE exchange_rates
  ADD CONSTRAINT ck_exchange_rates_pair CHECK (from_currency_id <> to_currency_id),
  ADD CONSTRAINT ck_exchange_rates_rate CHECK (rate > 0);

ALTER TABLE person_org_affiliations
  ADD CONSTRAINT ck_affiliations_dates CHECK (start_date IS NULL OR end_date IS NULL OR end_date >= start_date);

ALTER TABLE partners
  ADD CONSTRAINT ck_partners_exactly_one CHECK (num_nonnulls(person_id, organization_id) = 1),
  ADD CONSTRAINT ck_partners_kind_matches CHECK ((partner_kind = 'PERSON' AND person_id IS NOT NULL)
    OR (partner_kind = 'ORGANIZATION' AND organization_id IS NOT NULL));

ALTER TABLE partnerships
  ADD CONSTRAINT ck_partnerships_dates CHECK (start_date IS NULL OR end_date IS NULL OR end_date >= start_date);

ALTER TABLE visits ADD CONSTRAINT ck_visits_times CHECK (check_out_at IS NULL OR check_out_at >= check_in_at);

ALTER TABLE meeting_action_items
  ADD CONSTRAINT ck_action_items_completed CHECK ((status = 'COMPLETED') = (completed_at IS NOT NULL));

ALTER TABLE projects
  ADD CONSTRAINT ck_projects_budget CHECK (budget IS NULL OR budget >= 0),
  ADD CONSTRAINT ck_projects_currency CHECK (budget IS NULL OR currency_id IS NOT NULL),
  ADD CONSTRAINT ck_projects_dates CHECK (start_date IS NULL OR end_date IS NULL OR end_date >= start_date);

ALTER TABLE transactions
  ADD CONSTRAINT ck_transactions_amount CHECK (amount > 0),
  ADD CONSTRAINT ck_transactions_void CHECK ((status = 'VOIDED') = (voided_at IS NOT NULL)),
  ADD CONSTRAINT ck_transactions_void_reason CHECK (status <> 'VOIDED'
    OR (voided_by_user_id IS NOT NULL AND btrim(coalesce(void_reason, '')) <> ''));

ALTER TABLE invoices
  ADD CONSTRAINT ck_invoices_amounts CHECK (subtotal >= 0 AND tax_amount >= 0 AND total_amount = subtotal + tax_amount),
  ADD CONSTRAINT ck_invoices_paid CHECK (paid_amount >= 0 AND paid_amount <= total_amount),
  ADD CONSTRAINT ck_invoices_dates CHECK (issue_date IS NULL OR due_date IS NULL OR due_date >= issue_date);

ALTER TABLE invoice_items
  ADD CONSTRAINT ck_invoice_items_values CHECK (quantity > 0 AND unit_price >= 0 AND line_total = round(quantity * unit_price, 2));

ALTER TABLE payments ADD CONSTRAINT ck_payments_amount CHECK (amount > 0);

ALTER TABLE payroll_runs
  ADD CONSTRAINT ck_payroll_runs_period CHECK (period_month BETWEEN 1 AND 12 AND period_year BETWEEN 2000 AND 2100);

ALTER TABLE payroll_items
  ADD CONSTRAINT ck_payroll_items_amounts CHECK (base_amount >= 0 AND allowances >= 0 AND deductions >= 0
    AND net_amount = base_amount + allowances - deductions),
  ADD CONSTRAINT ck_payroll_items_net CHECK (net_amount >= 0);

ALTER TABLE vault_files
  ADD CONSTRAINT ck_vault_files_size CHECK (size_bytes >= 0),
  ADD CONSTRAINT ck_vault_files_checksum CHECK (checksum ~ '^[0-9a-f]{64}$'),
  ADD CONSTRAINT ck_vault_files_deleted CHECK ((deleted_at IS NULL) = (deleted_by_user_id IS NULL));

ALTER TABLE vault_folders ADD CONSTRAINT ck_vault_folders_not_own_parent CHECK (parent_id IS NULL OR parent_id <> id);

-- ============ 2. Partial and expression indexes ============
CREATE UNIQUE INDEX ux_users_email_lower ON users (lower(email));
CREATE UNIQUE INDEX ux_person_contacts_primary ON person_contacts (person_id, contact_type) WHERE is_primary;
CREATE UNIQUE INDEX ux_affiliations_person_org_role ON person_org_affiliations (person_id, organization_id, (coalesce(role_title, '')));
CREATE UNIQUE INDEX ux_organizations_registration ON organizations ((coalesce(country, '')), registration_no) WHERE registration_no IS NOT NULL;
CREATE UNIQUE INDEX ux_transaction_categories_root ON transaction_categories (company_id, name, category_type) WHERE parent_id IS NULL;
CREATE UNIQUE INDEX ux_vault_folders_root ON vault_folders (company_id, name) WHERE parent_id IS NULL;
CREATE UNIQUE INDEX ux_vault_files_name_in_folder ON vault_files (company_id, folder_id, original_name) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX ux_invoices_receivable_no ON invoices (company_id, invoice_no) WHERE direction = 'RECEIVABLE';
CREATE INDEX ix_refresh_tokens_cleanup ON refresh_tokens (expires_at) WHERE revoked_at IS NULL;
CREATE INDEX ix_vault_files_pending_scan ON vault_files (created_at) WHERE scan_status = 'PENDING';

-- ============ 3. Audit log: monthly partitions (UTC) ============
DROP TABLE audit_logs;

CREATE TABLE audit_logs (
  id                      BIGSERIAL,
  created_at              TIMESTAMPTZ(6) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  company_id              UUID,
  user_id                 UUID,
  actor_is_platform_admin BOOLEAN NOT NULL DEFAULT false,
  action                  VARCHAR(100) NOT NULL,
  entity                  VARCHAR(100) NOT NULL,
  record_id               VARCHAR(100),
  before_data             JSONB,
  after_data              JSONB,
  ip_address              VARCHAR(64),
  request_id              VARCHAR(64),
  CONSTRAINT audit_logs_pkey PRIMARY KEY (id, created_at),
  CONSTRAINT audit_logs_company_id_fkey FOREIGN KEY (company_id) REFERENCES companies (id) ON DELETE RESTRICT ON UPDATE CASCADE,
  CONSTRAINT audit_logs_user_id_fkey FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE RESTRICT ON UPDATE CASCADE
) PARTITION BY RANGE (created_at);

CREATE INDEX audit_logs_company_id_created_at_idx ON audit_logs (company_id, created_at);
CREATE INDEX audit_logs_user_id_created_at_idx ON audit_logs (user_id, created_at);
CREATE INDEX audit_logs_entity_record_id_idx ON audit_logs (entity, record_id);

CREATE TABLE audit_logs_default PARTITION OF audit_logs DEFAULT;

-- Run by the maintenance job as the owner role, never by the application.
CREATE FUNCTION audit_create_partition(p_month date) RETURNS void
LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  first_day date := date_trunc('month', p_month)::date;
  next_day  date := (date_trunc('month', p_month) + interval '1 month')::date;
BEGIN
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF audit_logs FOR VALUES FROM (%L) TO (%L)',
    'audit_logs_' || to_char(first_day, 'YYYY_MM'),
    first_day::text || ' 00:00:00+00', next_day::text || ' 00:00:00+00');
END $$;

SELECT audit_create_partition((date_trunc('month', now() AT TIME ZONE 'UTC') + make_interval(months => m))::date)
FROM generate_series(0, 3) AS m;

-- ============ 4. Triggers ============

-- 4.1 Append-only history
CREATE FUNCTION trg_append_only() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME;
END $$;

CREATE TRIGGER trg_audit_logs_append_only BEFORE UPDATE OR DELETE ON audit_logs
  FOR EACH ROW EXECUTE FUNCTION trg_append_only();
CREATE TRIGGER trg_status_history_append_only BEFORE UPDATE OR DELETE ON partnership_status_history
  FOR EACH ROW EXECUTE FUNCTION trg_append_only();

-- 4.2 Trees: no cycles (departments, categories, folders, managers)
CREATE FUNCTION trg_no_cycle() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  parent_column text := TG_ARGV[0];
  current_id uuid := (to_jsonb(NEW) ->> TG_ARGV[0])::uuid;
  steps int := 0;
BEGIN
  IF current_id IS NULL THEN RETURN NEW; END IF;
  -- Serialize tree writes inside one company.
  PERFORM pg_advisory_xact_lock(hashtext(TG_TABLE_NAME), hashtext(NEW.company_id::text));
  WHILE current_id IS NOT NULL LOOP
    steps := steps + 1;
    IF current_id = NEW.id OR steps > 1000 THEN
      RAISE EXCEPTION 'cycle in %', TG_TABLE_NAME;
    END IF;
    EXECUTE format('SELECT %I FROM %I WHERE company_id = $1 AND id = $2', parent_column, TG_TABLE_NAME)
      INTO current_id USING NEW.company_id, current_id;
  END LOOP;
  RETURN NEW;
END $$;

CREATE TRIGGER trg_departments_no_cycle BEFORE INSERT OR UPDATE OF parent_id ON departments
  FOR EACH ROW EXECUTE FUNCTION trg_no_cycle('parent_id');
CREATE TRIGGER trg_categories_no_cycle BEFORE INSERT OR UPDATE OF parent_id ON transaction_categories
  FOR EACH ROW EXECUTE FUNCTION trg_no_cycle('parent_id');
CREATE TRIGGER trg_folders_no_cycle BEFORE INSERT OR UPDATE OF parent_id ON vault_folders
  FOR EACH ROW EXECUTE FUNCTION trg_no_cycle('parent_id');
CREATE TRIGGER trg_employees_no_cycle BEFORE INSERT OR UPDATE OF manager_id ON employees
  FOR EACH ROW EXECUTE FUNCTION trg_no_cycle('manager_id');

-- 4.3 Categories: child type must match parent; type never changes
CREATE FUNCTION trg_category_type() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.category_type <> OLD.category_type THEN
    RAISE EXCEPTION 'category type cannot change';
  END IF;
  IF NEW.parent_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM transaction_categories p
    WHERE p.company_id = NEW.company_id AND p.id = NEW.parent_id AND p.category_type = NEW.category_type) THEN
    RAISE EXCEPTION 'category type differs from parent';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_categories_type BEFORE INSERT OR UPDATE ON transaction_categories
  FOR EACH ROW EXECUTE FUNCTION trg_category_type();

-- 4.4 Transactions
CREATE FUNCTION trg_transactions_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'transactions cannot be deleted, void them';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'POSTED' THEN RAISE EXCEPTION 'a new transaction must be POSTED'; END IF;
    IF NEW.category_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM transaction_categories c
      WHERE c.company_id = NEW.company_id AND c.id = NEW.category_id AND c.is_active
        AND c.category_type::text = NEW.transaction_type::text) THEN
      RAISE EXCEPTION 'category is inactive or has another type';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status = 'VOIDED' THEN
    RAISE EXCEPTION 'a voided transaction cannot change';
  END IF;
  IF (NEW.company_id, NEW.currency_id, NEW.category_id, NEW.project_id, NEW.created_by_user_id,
      NEW.transaction_type, NEW.payment_method, NEW.amount, NEW.transaction_date)
     IS DISTINCT FROM
     (OLD.company_id, OLD.currency_id, OLD.category_id, OLD.project_id, OLD.created_by_user_id,
      OLD.transaction_type, OLD.payment_method, OLD.amount, OLD.transaction_date) THEN
    RAISE EXCEPTION 'financial fields of a transaction cannot change';
  END IF;
  IF NEW.status = 'VOIDED' AND EXISTS (
    SELECT 1 FROM payments p WHERE p.company_id = OLD.company_id AND p.transaction_id = OLD.id) THEN
    RAISE EXCEPTION 'a payment transaction cannot be voided';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_transactions_guard BEFORE INSERT OR UPDATE OR DELETE ON transactions
  FOR EACH ROW EXECUTE FUNCTION trg_transactions_guard();

-- 4.5 Invoices
CREATE FUNCTION trg_invoices_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  items_total numeric(18,2);
  items_count int;
  payments_total numeric(18,2);
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'DRAFT' THEN RAISE EXCEPTION 'only draft invoices can be deleted'; END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'DRAFT' OR NEW.paid_amount <> 0 THEN
      RAISE EXCEPTION 'a new invoice must be an unpaid DRAFT';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.company_id <> OLD.company_id THEN RAISE EXCEPTION 'company cannot change'; END IF;
  IF OLD.status = 'CANCELLED' THEN RAISE EXCEPTION 'a cancelled invoice cannot change'; END IF;

  IF OLD.status <> 'DRAFT' AND
     (NEW.partner_id, NEW.project_id, NEW.currency_id, NEW.invoice_no, NEW.direction,
      NEW.subtotal, NEW.tax_amount, NEW.total_amount, NEW.issue_date)
     IS DISTINCT FROM
     (OLD.partner_id, OLD.project_id, OLD.currency_id, OLD.invoice_no, OLD.direction,
      OLD.subtotal, OLD.tax_amount, OLD.total_amount, OLD.issue_date) THEN
    RAISE EXCEPTION 'an issued invoice is locked';
  END IF;

  IF NEW.status <> OLD.status AND NOT (
       (OLD.status = 'DRAFT' AND NEW.status = 'ISSUED')
    OR (OLD.status = 'ISSUED' AND NEW.status IN ('PARTIALLY_PAID', 'PAID', 'OVERDUE', 'CANCELLED'))
    OR (OLD.status = 'OVERDUE' AND NEW.status IN ('PARTIALLY_PAID', 'PAID', 'CANCELLED'))
    OR (OLD.status = 'PARTIALLY_PAID' AND NEW.status IN ('PAID', 'OVERDUE'))) THEN
    RAISE EXCEPTION 'invalid invoice status transition % to %', OLD.status, NEW.status;
  END IF;

  SELECT coalesce(sum(amount), 0) INTO payments_total
    FROM payments WHERE company_id = NEW.company_id AND invoice_id = NEW.id;
  IF NEW.paid_amount <> payments_total THEN
    RAISE EXCEPTION 'paid_amount must equal the sum of payments';
  END IF;

  IF NEW.status = 'ISSUED' AND OLD.status = 'DRAFT' THEN
    SELECT coalesce(sum(line_total), 0), count(*) INTO items_total, items_count
      FROM invoice_items WHERE company_id = NEW.company_id AND invoice_id = NEW.id;
    IF items_count = 0 OR items_total <> NEW.subtotal OR NEW.total_amount <= 0
       OR NEW.issue_date IS NULL OR NEW.due_date IS NULL THEN
      RAISE EXCEPTION 'invoice cannot be issued: items, totals or dates do not match';
    END IF;
  END IF;

  IF (NEW.status IN ('DRAFT', 'ISSUED', 'CANCELLED') AND NEW.paid_amount <> 0)
     OR (NEW.status = 'PARTIALLY_PAID' AND NOT (NEW.paid_amount > 0 AND NEW.paid_amount < NEW.total_amount))
     OR (NEW.status = 'PAID' AND NEW.paid_amount < NEW.total_amount)
     OR (NEW.status = 'OVERDUE' AND NEW.paid_amount >= NEW.total_amount) THEN
    RAISE EXCEPTION 'invoice status does not match the paid amount';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_invoices_guard BEFORE INSERT OR UPDATE OR DELETE ON invoices
  FOR EACH ROW EXECUTE FUNCTION trg_invoices_guard();

-- 4.6 Invoice items: draft parent only, never move
CREATE FUNCTION trg_invoice_items_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  item invoice_items%ROWTYPE;
  parent_status "invoice_status";
BEGIN
  IF TG_OP = 'DELETE' THEN item := OLD; ELSE item := NEW; END IF;
  IF TG_OP = 'UPDATE' AND (NEW.invoice_id, NEW.company_id) IS DISTINCT FROM (OLD.invoice_id, OLD.company_id) THEN
    RAISE EXCEPTION 'an item cannot move to another invoice';
  END IF;
  SELECT status INTO parent_status FROM invoices
    WHERE company_id = item.company_id AND id = item.invoice_id FOR UPDATE;
  -- No parent row on delete means the draft itself is being deleted (cascade).
  IF FOUND AND parent_status <> 'DRAFT' THEN
    RAISE EXCEPTION 'items can change on draft invoices only';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_invoice_items_guard BEFORE INSERT OR UPDATE OR DELETE ON invoice_items
  FOR EACH ROW EXECUTE FUNCTION trg_invoice_items_guard();

-- 4.7 Payments: matching transaction, insert only, invoice synced
CREATE FUNCTION trg_payments_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  inv invoices%ROWTYPE;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'payments cannot be changed or deleted';
  END IF;
  SELECT * INTO inv FROM invoices WHERE company_id = NEW.company_id AND id = NEW.invoice_id FOR UPDATE;
  IF NOT FOUND OR inv.status NOT IN ('ISSUED', 'PARTIALLY_PAID', 'OVERDUE') THEN
    RAISE EXCEPTION 'invoice does not accept payments';
  END IF;
  IF NEW.transaction_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM transactions t
    WHERE t.company_id = NEW.company_id AND t.id = NEW.transaction_id AND t.status = 'POSTED'
      AND t.amount = NEW.amount AND t.currency_id = inv.currency_id
      AND t.payment_method = NEW.payment_method AND t.project_id IS NOT DISTINCT FROM inv.project_id
      AND t.transaction_type = (CASE inv.direction WHEN 'RECEIVABLE' THEN 'INCOME' ELSE 'EXPENSE' END)::"transaction_type") THEN
    RAISE EXCEPTION 'payment needs a matching posted transaction';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_payments_guard BEFORE INSERT OR UPDATE OR DELETE ON payments
  FOR EACH ROW EXECUTE FUNCTION trg_payments_guard();

CREATE FUNCTION trg_payments_sync() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  paid numeric(18,2);
BEGIN
  SELECT sum(amount) INTO paid FROM payments WHERE company_id = NEW.company_id AND invoice_id = NEW.invoice_id;
  UPDATE invoices SET
    paid_amount = paid,
    status = CASE WHEN paid >= total_amount THEN 'PAID' ELSE 'PARTIALLY_PAID' END::"invoice_status",
    updated_at = now()
  WHERE company_id = NEW.company_id AND id = NEW.invoice_id;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_payments_sync AFTER INSERT ON payments
  FOR EACH ROW EXECUTE FUNCTION trg_payments_sync();

-- 4.8 Payroll
CREATE FUNCTION trg_payroll_runs_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'payroll runs cannot be deleted, cancel them'; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'DRAFT' OR NEW.approved_at IS NOT NULL OR NEW.approved_by_user_id IS NOT NULL OR NEW.paid_at IS NOT NULL THEN
      RAISE EXCEPTION 'a new payroll run must be a clean DRAFT';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.company_id <> OLD.company_id THEN RAISE EXCEPTION 'company cannot change'; END IF;
  IF OLD.status IN ('PAID', 'CANCELLED') THEN RAISE EXCEPTION 'this payroll run is locked'; END IF;

  IF OLD.status = 'DRAFT' AND NEW.status IN ('DRAFT', 'CANCELLED') THEN
    IF NEW.approved_at IS NOT NULL OR NEW.approved_by_user_id IS NOT NULL OR NEW.paid_at IS NOT NULL THEN
      RAISE EXCEPTION 'approval and payment data are not allowed here';
    END IF;
  ELSIF OLD.status = 'DRAFT' AND NEW.status = 'PROCESSING' THEN
    IF NEW.approved_at IS NULL OR NEW.approved_by_user_id IS NULL OR NEW.paid_at IS NOT NULL
       OR NOT EXISTS (SELECT 1 FROM payroll_items i WHERE i.company_id = NEW.company_id AND i.payroll_run_id = NEW.id) THEN
      RAISE EXCEPTION 'approval needs an approver, a time and at least one item';
    END IF;
  ELSIF OLD.status = 'PROCESSING' AND NEW.status = 'PAID' THEN
    IF NEW.paid_at IS NULL OR NEW.paid_at < OLD.approved_at THEN
      RAISE EXCEPTION 'payment time is missing or before approval';
    END IF;
  ELSE
    RAISE EXCEPTION 'invalid payroll transition % to %', OLD.status, NEW.status;
  END IF;

  IF OLD.status = 'PROCESSING' AND
     (NEW.currency_id, NEW.period_year, NEW.period_month, NEW.approved_at, NEW.approved_by_user_id)
     IS DISTINCT FROM
     (OLD.currency_id, OLD.period_year, OLD.period_month, OLD.approved_at, OLD.approved_by_user_id) THEN
    RAISE EXCEPTION 'an approved payroll run is locked';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_payroll_runs_guard BEFORE INSERT OR UPDATE OR DELETE ON payroll_runs
  FOR EACH ROW EXECUTE FUNCTION trg_payroll_runs_guard();

CREATE FUNCTION trg_payroll_items_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE
  parent_status "payroll_status";
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'payroll items cannot be deleted'; END IF;
  IF TG_OP = 'UPDATE' AND (NEW.payroll_run_id, NEW.company_id, NEW.employee_id)
     IS DISTINCT FROM (OLD.payroll_run_id, OLD.company_id, OLD.employee_id) THEN
    RAISE EXCEPTION 'a payroll item cannot move';
  END IF;
  SELECT status INTO parent_status FROM payroll_runs
    WHERE company_id = NEW.company_id AND id = NEW.payroll_run_id FOR UPDATE;
  IF parent_status IS DISTINCT FROM 'DRAFT' THEN
    RAISE EXCEPTION 'items can change on draft payroll runs only';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_payroll_items_guard BEFORE INSERT OR UPDATE OR DELETE ON payroll_items
  FOR EACH ROW EXECUTE FUNCTION trg_payroll_items_guard();

-- 4.9 Visits: close once
CREATE FUNCTION trg_visits_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF OLD.check_out_at IS NOT NULL AND
     (NEW.check_in_at, NEW.check_out_at) IS DISTINCT FROM (OLD.check_in_at, OLD.check_out_at) THEN
    RAISE EXCEPTION 'the visit is already closed';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_visits_guard BEFORE UPDATE ON visits FOR EACH ROW EXECUTE FUNCTION trg_visits_guard();

-- ============ 5. Row-Level Security ============
CREATE FUNCTION app_company_id() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('app.company_id', true), '')::uuid $$;
CREATE FUNCTION app_user_id() RETURNS uuid LANGUAGE sql STABLE AS
  $$ SELECT nullif(current_setting('app.user_id', true), '')::uuid $$;

ALTER TABLE companies ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON companies USING (id = app_company_id()) WITH CHECK (id = app_company_id());

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'departments','positions','employees','user_company_access','roles','user_roles',
    'user_permission_overrides','partnerships','partnership_status_history','meetings',
    'meeting_attendees','meeting_action_items','visits','projects','transaction_categories',
    'transactions','invoices','invoice_items','payments','payroll_runs','payroll_items',
    'vault_folders','vault_files','audit_logs'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    IF t <> 'audit_logs' THEN
      EXECUTE format('CREATE POLICY tenant_isolation ON %I USING (company_id = app_company_id()) WITH CHECK (company_id = app_company_id())', t);
    END IF;
  END LOOP;
END $$;

-- A user reads their own memberships before choosing a company.
CREATE POLICY self_access ON user_company_access FOR SELECT USING (user_id = app_user_id());
CREATE POLICY self_access ON user_roles FOR SELECT USING (user_id = app_user_id());
CREATE POLICY self_access ON user_permission_overrides FOR SELECT USING (user_id = app_user_id());

-- The login flow locks its membership row (FOR SHARE) before the company is set.
-- Row locks use UPDATE policies; WITH CHECK still blocks writes outside the company context.
CREATE POLICY self_lock ON user_company_access FOR UPDATE
  USING (user_id = app_user_id()) WITH CHECK (company_id = app_company_id());

-- Role permissions follow the company of the role.
ALTER TABLE role_permissions ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON role_permissions
  USING (EXISTS (SELECT 1 FROM roles r WHERE r.id = role_id AND r.company_id = app_company_id()))
  WITH CHECK (EXISTS (SELECT 1 FROM roles r WHERE r.id = role_id AND r.company_id = app_company_id()));

-- Audit: read own company; write own company or company-less events (login).
CREATE POLICY tenant_isolation ON audit_logs FOR SELECT USING (company_id = app_company_id());
CREATE POLICY audit_insert ON audit_logs FOR INSERT WITH CHECK (company_id IS NULL OR company_id = app_company_id());

-- ============ 6. Grants (least privilege) ============
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, martini_app;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, martini_app;
REVOKE EXECUTE ON FUNCTION audit_create_partition(date) FROM PUBLIC;

GRANT SELECT, INSERT, UPDATE ON
  companies, persons, person_contacts, departments, positions, employees, users, user_company_access,
  roles, refresh_tokens, currencies, exchange_rates, sectors, organizations, person_org_affiliations,
  partners, partnerships, meetings, meeting_attendees, meeting_action_items, visits, projects,
  transaction_categories, transactions, invoices, invoice_items, payroll_runs, payroll_items,
  vault_folders, vault_files
TO martini_app;

GRANT SELECT ON permissions, partnership_statuses TO martini_app;
GRANT SELECT, INSERT ON audit_logs, partnership_status_history, payments TO martini_app;
GRANT SELECT, INSERT, DELETE ON role_permissions, user_roles TO martini_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_permission_overrides TO martini_app;
GRANT DELETE ON refresh_tokens, person_contacts, person_org_affiliations, meeting_attendees,
  invoices, invoice_items TO martini_app;
GRANT USAGE, SELECT ON SEQUENCE audit_logs_id_seq TO martini_app;
