# frozen_string_literal: true

class CreateOrdersManualTenders < ActiveRecord::Migration[8.1]
  def up
    create_table :orders_manual_tenders, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :order_id, null: false
      t.uuid :accepted_by_id, null: false
      t.string :status, null: false, default: "accepted"
      t.bigint :tendered_minor, null: false
      t.bigint :amount_due_minor, null: false
      t.bigint :received_minor, null: false
      t.bigint :change_minor, null: false
      t.string :currency, limit: 3, null: false
      t.string :receipt_reference, limit: 120
      t.string :idempotency_key_digest, limit: 64, null: false
      t.string :request_digest, limit: 64, null: false
      t.timestamptz :accepted_at, null: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end

    add_index :orders_manual_tenders, :order_id, unique: true
    add_index :orders_manual_tenders, :idempotency_key_digest, unique: true,
              name: "idx_manual_tenders_idempotency_digest"
    add_index :orders_manual_tenders, %i[accepted_by_id accepted_at],
              name: "idx_manual_tenders_actor_accepted_at"

    add_check_constraint :orders_manual_tenders,
      "status = 'accepted'",
      name: "orders_manual_tenders_status_check"
    add_check_constraint :orders_manual_tenders,
      "tendered_minor >= amount_due_minor AND amount_due_minor > 0 AND " \
      "received_minor = amount_due_minor AND change_minor = tendered_minor - received_minor",
      name: "orders_manual_tenders_amounts_check"
    add_check_constraint :orders_manual_tenders,
      "currency ~ '^[A-Z]{3}$'",
      name: "orders_manual_tenders_currency_check"
    add_check_constraint :orders_manual_tenders,
      "idempotency_key_digest ~ '^[0-9a-f]{64}$' AND request_digest ~ '^[0-9a-f]{64}$'",
      name: "orders_manual_tenders_digest_check"
    add_check_constraint :orders_manual_tenders,
      "lock_version >= 0",
      name: "orders_manual_tenders_lock_version_check"

    add_foreign_key :orders_manual_tenders, :orders_orders, column: :order_id, on_delete: :restrict
    add_foreign_key :orders_manual_tenders, :core_users, column: :accepted_by_id, on_delete: :restrict
    add_foreign_key :finance_ledger_entries, :orders_manual_tenders,
                    column: :manual_tender_id, on_delete: :restrict
    add_foreign_key :orders_refunds, :orders_manual_tenders,
                    column: :manual_tender_id, on_delete: :restrict

    create_manual_tender_integrity_triggers
  end

  def down
    execute "DROP TRIGGER IF EXISTS trg_orders_manual_tender_immutable ON orders_manual_tenders;"
    execute "DROP FUNCTION IF EXISTS orders_manual_tender_immutable();"
    execute "DROP TRIGGER IF EXISTS trg_orders_manual_tender_integrity ON orders_manual_tenders;"
    execute "DROP FUNCTION IF EXISTS orders_manual_tender_integrity();"
    execute "DROP TRIGGER IF EXISTS trg_manual_tender_refund_integrity ON orders_refunds;"
    execute "DROP FUNCTION IF EXISTS orders_manual_tender_refund_integrity();"
    execute "DROP TRIGGER IF EXISTS trg_finance_manual_tender_integrity ON finance_ledger_entries;"
    execute "DROP FUNCTION IF EXISTS finance_manual_tender_integrity();"
    remove_foreign_key :orders_refunds, column: :manual_tender_id
    remove_foreign_key :finance_ledger_entries, column: :manual_tender_id
    drop_table :orders_manual_tenders
  end

  private

  def create_manual_tender_integrity_triggers
    execute <<~SQL
      CREATE OR REPLACE FUNCTION finance_manual_tender_integrity()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      DECLARE
        tender_order_id uuid;
        tender_event_id uuid;
        tender_currency text;
        tender_status text;
        refund_tender_id uuid;
      BEGIN
        IF NEW.manual_tender_id IS NULL THEN
          RETURN NEW;
        END IF;

        SELECT tender.order_id, orders.event_id, orders.settlement_currency, tender.status
          INTO tender_order_id, tender_event_id, tender_currency, tender_status
        FROM orders_manual_tenders AS tender
        JOIN orders_orders AS orders ON orders.id = tender.order_id
        WHERE tender.id = NEW.manual_tender_id;

        IF tender_order_id IS NULL OR tender_status IS DISTINCT FROM 'accepted' OR
           NEW.order_id IS DISTINCT FROM tender_order_id OR
           NEW.event_id IS DISTINCT FROM tender_event_id OR NEW.currency IS DISTINCT FROM tender_currency OR
           NEW.payment_id IS NOT NULL THEN
          RAISE EXCEPTION 'finance_ledger_manual_tender_scope' USING ERRCODE = '23514';
        END IF;

        IF NEW.type = 'sale' AND NEW.refund_id IS NOT NULL THEN
          RAISE EXCEPTION 'finance_ledger_manual_tender_sale_shape' USING ERRCODE = '23514';
        END IF;

        IF NEW.refund_id IS NOT NULL THEN
          SELECT manual_tender_id INTO refund_tender_id
          FROM orders_refunds WHERE id = NEW.refund_id;
          IF refund_tender_id IS DISTINCT FROM NEW.manual_tender_id THEN
            RAISE EXCEPTION 'finance_ledger_manual_tender_refund_scope' USING ERRCODE = '23514';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER trg_finance_manual_tender_integrity
        BEFORE INSERT OR UPDATE ON finance_ledger_entries
        FOR EACH ROW EXECUTE FUNCTION finance_manual_tender_integrity();

      CREATE OR REPLACE FUNCTION orders_manual_tender_refund_integrity()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      DECLARE
        order_event_id uuid;
        tender_status text;
        tender_amount bigint;
        tender_currency text;
      BEGIN
        IF NEW.manual_tender_id IS NULL THEN
          RETURN NEW;
        END IF;

        SELECT orders.event_id, tenders.status, tenders.amount_due_minor, tenders.currency
          INTO order_event_id, tender_status, tender_amount, tender_currency
        FROM orders_manual_tenders AS tenders
        JOIN orders_orders AS orders ON orders.id = tenders.order_id
        WHERE tenders.id = NEW.manual_tender_id;

        IF NEW.type <> 'item_refund' OR tender_status IS DISTINCT FROM 'accepted' OR
           NEW.payment_id IS NOT NULL OR NEW.currency IS DISTINCT FROM tender_currency OR
           NEW.amount_minor > tender_amount THEN
          RAISE EXCEPTION 'orders_manual_tender_refund_integrity' USING ERRCODE = '23514';
        END IF;

        IF NEW.event_cancellation_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM events_event_cancellations AS cancellations
          WHERE cancellations.id = NEW.event_cancellation_id
            AND cancellations.event_id = order_event_id
        ) THEN
          RAISE EXCEPTION 'orders_refund_cancellation_event_scope' USING ERRCODE = '23514';
        END IF;

        IF NEW.status IN ('created', 'pending_funds', 'processing', 'manual_review', 'succeeded') AND
           (SELECT COALESCE(SUM(amount_minor), 0)
            FROM orders_refunds
            WHERE manual_tender_id = NEW.manual_tender_id
              AND status IN ('created', 'pending_funds', 'processing', 'manual_review', 'succeeded')
              AND id IS DISTINCT FROM NEW.id) + NEW.amount_minor > tender_amount THEN
          RAISE EXCEPTION 'orders_manual_tender_refunds_amount_exceeded' USING ERRCODE = '23514';
        END IF;

        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER trg_manual_tender_refund_integrity
        BEFORE INSERT OR UPDATE ON orders_refunds
        FOR EACH ROW EXECUTE FUNCTION orders_manual_tender_refund_integrity();

      CREATE OR REPLACE FUNCTION orders_manual_tender_integrity()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      DECLARE
        order_channel text;
        order_status text;
        order_total bigint;
        order_currency text;
      BEGIN
        SELECT sales_channel, status, total_minor, charge_currency
          INTO order_channel, order_status, order_total, order_currency
        FROM orders_orders WHERE id = NEW.order_id;

        IF order_channel IS DISTINCT FROM 'walk_up' OR order_status IS DISTINCT FROM 'pending_payment' OR
           order_total IS DISTINCT FROM NEW.amount_due_minor OR order_currency IS DISTINCT FROM NEW.currency OR
           EXISTS (SELECT 1 FROM orders_payments WHERE order_id = NEW.order_id) THEN
          RAISE EXCEPTION 'orders_manual_tender_order_scope' USING ERRCODE = '23514';
        END IF;

        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER trg_orders_manual_tender_integrity
        BEFORE INSERT ON orders_manual_tenders
        FOR EACH ROW EXECUTE FUNCTION orders_manual_tender_integrity();

      CREATE OR REPLACE FUNCTION orders_manual_tender_immutable()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      BEGIN
        RAISE EXCEPTION 'orders_manual_tender_immutable' USING ERRCODE = '40001';
      END;
      $$;

      CREATE TRIGGER trg_orders_manual_tender_immutable
        BEFORE UPDATE OR DELETE ON orders_manual_tenders
        FOR EACH ROW EXECUTE FUNCTION orders_manual_tender_immutable();
    SQL
  end
end
