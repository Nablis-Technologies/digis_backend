# frozen_string_literal: true

class CreateTicketingAdmissionSlotSeatAssignments < ActiveRecord::Migration[8.1]
  def change
    create_table :ticketing_admission_slot_seat_assignments, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :admission_slot_id, null: false
      t.uuid :event_date_id, null: false
      t.uuid :event_seat_id, null: false
      t.uuid :event_seat_reservation_id, null: false
      t.uuid :release_refund_item_id
      t.string :status, null: false, default: "assigned"
      t.string :release_reason
      t.timestamptz :assigned_at, null: false
      t.timestamptz :released_at
      t.timestamps
    end

    add_foreign_key :ticketing_admission_slot_seat_assignments, :ticketing_admission_slots,
                    column: :admission_slot_id, on_delete: :restrict,
                    name: "fk_ticket_seat_assignments_slot"
    add_foreign_key :ticketing_admission_slot_seat_assignments, :events_event_dates,
                    column: :event_date_id, on_delete: :restrict,
                    name: "fk_ticket_seat_assignments_date"
    add_foreign_key :ticketing_admission_slot_seat_assignments, :events_event_seats,
                    column: :event_seat_id, on_delete: :restrict,
                    name: "fk_ticket_seat_assignments_seat"
    add_foreign_key :ticketing_admission_slot_seat_assignments, :catalog_event_seat_reservations,
                    column: :event_seat_reservation_id, on_delete: :restrict,
                    name: "fk_ticket_seat_assignments_reservation"
    add_foreign_key :ticketing_admission_slot_seat_assignments, :orders_refund_items,
                    column: :release_refund_item_id, on_delete: :restrict,
                    name: "fk_ticket_seat_assignments_refund_item"

    add_index :ticketing_admission_slot_seat_assignments,
              [ :admission_slot_id, :event_date_id ],
              unique: true,
              where: "status = 'assigned'",
              name: "idx_ticket_seat_assignments_active_slot_date"
    add_index :ticketing_admission_slot_seat_assignments,
              :event_seat_id,
              unique: true,
              where: "status = 'assigned'",
              name: "idx_ticket_seat_assignments_active_seat"
    add_index :ticketing_admission_slot_seat_assignments, :event_seat_reservation_id, unique: true,
              name: "idx_ticket_seat_assignments_reservation"
    add_index :ticketing_admission_slot_seat_assignments,
              [ :admission_slot_id, :status, :event_date_id ],
              name: "idx_ticket_seat_assignments_slot_status"
    add_index :ticketing_admission_slot_seat_assignments, :release_refund_item_id,
              name: "idx_ticket_seat_assignments_refund_item"

    add_check_constraint :ticketing_admission_slot_seat_assignments,
      "status IN ('assigned', 'released')",
      name: "chk_ticket_seat_assignments_status"
    add_check_constraint :ticketing_admission_slot_seat_assignments,
      "(status = 'assigned' AND released_at IS NULL AND release_reason IS NULL AND release_refund_item_id IS NULL) " \
        "OR (status = 'released' AND released_at IS NOT NULL AND " \
        "((release_reason = 'item_refunded' AND release_refund_item_id IS NOT NULL) OR " \
        "(release_reason = 'gift_expired' AND release_refund_item_id IS NULL)))",
      name: "chk_ticket_seat_assignments_release_state"

    reversible do |direction|
      direction.up do
        execute <<~SQL
          CREATE FUNCTION protect_ticket_seat_assignment_history()
          RETURNS trigger
          LANGUAGE plpgsql
          AS $$
          BEGIN
            IF TG_OP = 'DELETE' THEN
              RAISE EXCEPTION 'ticket seat assignments are append-only';
            END IF;

            IF ROW(
              NEW.admission_slot_id,
              NEW.event_date_id,
              NEW.event_seat_id,
              NEW.event_seat_reservation_id,
              NEW.assigned_at
            ) IS DISTINCT FROM ROW(
              OLD.admission_slot_id,
              OLD.event_date_id,
              OLD.event_seat_id,
              OLD.event_seat_reservation_id,
              OLD.assigned_at
            ) THEN
              RAISE EXCEPTION 'ticket seat assignment identity is immutable';
            END IF;

            IF OLD.status <> 'assigned' OR NEW.status <> 'released' OR NEW.released_at IS NULL THEN
              RAISE EXCEPTION 'ticket seat assignment can only transition from assigned to released';
            END IF;

            RETURN NEW;
          END;
          $$;

          CREATE TRIGGER ticket_seat_assignment_history_guard
          BEFORE UPDATE OR DELETE ON ticketing_admission_slot_seat_assignments
          FOR EACH ROW EXECUTE FUNCTION protect_ticket_seat_assignment_history();
        SQL
      end

      direction.down do
        execute <<~SQL
          DROP TRIGGER IF EXISTS ticket_seat_assignment_history_guard ON ticketing_admission_slot_seat_assignments;
          DROP FUNCTION IF EXISTS protect_ticket_seat_assignment_history();
        SQL
      end
    end
  end
end
