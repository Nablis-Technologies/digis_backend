# frozen_string_literal: true

class CreateEventsEventCancellationManualTenders < ActiveRecord::Migration[8.1]
  def change
    create_table :events_event_cancellation_manual_tenders, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :event_cancellation_id, null: false
      t.uuid :manual_tender_id, null: false
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.timestamptz :next_retry_at
      t.timestamptz :resolved_at
      t.text :last_error
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end

    add_index :events_event_cancellation_manual_tenders,
      %i[event_cancellation_id manual_tender_id], unique: true,
      name: "idx_event_cancellation_manual_tenders_unique"
    add_index :events_event_cancellation_manual_tenders,
      %i[event_cancellation_id status next_retry_at],
      name: "idx_event_cancellation_manual_tenders_work"
    add_index :events_event_cancellation_manual_tenders, :manual_tender_id

    add_foreign_key :events_event_cancellation_manual_tenders, :events_event_cancellations,
                    column: :event_cancellation_id, on_delete: :cascade
    add_foreign_key :events_event_cancellation_manual_tenders, :orders_manual_tenders,
                    column: :manual_tender_id, on_delete: :restrict

    add_check_constraint :events_event_cancellation_manual_tenders,
      "status IN ('pending','processing','manual_review','resolved','failed')",
      name: "event_cancellation_manual_tenders_status_check"
    add_check_constraint :events_event_cancellation_manual_tenders,
      "attempts >= 0 AND lock_version >= 0",
      name: "event_cancellation_manual_tenders_counters_check"
    add_check_constraint :events_event_cancellation_manual_tenders,
      "(status = 'resolved' AND resolved_at IS NOT NULL) OR " \
      "(status <> 'resolved' AND resolved_at IS NULL)",
      name: "event_cancellation_manual_tenders_resolved_shape_check"

    execute <<~SQL
      CREATE OR REPLACE FUNCTION event_cancellation_manual_tender_integrity()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      DECLARE
        cancellation_event_id uuid;
        tender_event_id uuid;
        tender_status text;
        accepted_at timestamptz;
      BEGIN
        SELECT event_id INTO cancellation_event_id
        FROM events_event_cancellations
        WHERE id = NEW.event_cancellation_id;

        SELECT orders.event_id, tenders.status, tenders.accepted_at
          INTO tender_event_id, tender_status, accepted_at
        FROM orders_manual_tenders AS tenders
        JOIN orders_orders AS orders ON orders.id = tenders.order_id
        WHERE tenders.id = NEW.manual_tender_id;

        IF cancellation_event_id IS DISTINCT FROM tender_event_id OR
           tender_status IS DISTINCT FROM 'accepted' OR accepted_at IS NULL THEN
          RAISE EXCEPTION 'event_cancellation_manual_tender_scope' USING ERRCODE = '23514';
        END IF;

        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER trg_event_cancellation_manual_tender_integrity
        BEFORE INSERT OR UPDATE ON events_event_cancellation_manual_tenders
        FOR EACH ROW EXECUTE FUNCTION event_cancellation_manual_tender_integrity();
    SQL
  end
end
