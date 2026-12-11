# frozen_string_literal: true

class CreateCatalogEventSeatReservations < ActiveRecord::Migration[8.1]
  def change
    create_table :catalog_event_seat_reservations, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :reservation_group_id, null: false
      t.uuid :order_item_id, null: false
      t.uuid :event_date_id, null: false
      t.uuid :event_seat_id, null: false
      t.uuid :product_access_id, null: false
      t.integer :package_unit_number, null: false
      t.integer :admission_position, null: false
      t.string :status, null: false, default: "held"
      t.datetime :expires_at, null: false
      t.datetime :committed_at
      t.datetime :released_at
      t.string :request_fingerprint, null: false, limit: 64
      t.timestamps
    end

    add_foreign_key :catalog_event_seat_reservations, :orders_order_items,
                    column: :order_item_id, on_delete: :restrict
    add_foreign_key :catalog_event_seat_reservations, :events_event_dates,
                    column: :event_date_id, on_delete: :restrict
    add_foreign_key :catalog_event_seat_reservations, :events_event_seats,
                    column: :event_seat_id, on_delete: :restrict
    add_foreign_key :catalog_event_seat_reservations, :catalog_product_accesses,
                    column: :product_access_id, on_delete: :restrict

    add_index :catalog_event_seat_reservations, :reservation_group_id
    add_index :catalog_event_seat_reservations, [ :event_date_id, :status, :expires_at ],
              name: "idx_event_seat_reservations_expiry"
    add_index :catalog_event_seat_reservations, [ :order_item_id, :event_date_id, :package_unit_number,
                                                  :admission_position ],
              unique: true, name: "idx_event_seat_reservations_order_slot"
    add_index :catalog_event_seat_reservations, :event_seat_id,
              unique: true,
              where: "status IN ('held', 'committed')",
              name: "idx_event_seat_reservations_live_seat"

    add_check_constraint :catalog_event_seat_reservations,
                         "reservation_group_id = order_item_id",
                         name: "chk_event_seat_reservation_group_order_item"
    add_check_constraint :catalog_event_seat_reservations,
                         "package_unit_number > 0 AND admission_position > 0",
                         name: "chk_event_seat_reservation_slot_positive"
    add_check_constraint :catalog_event_seat_reservations,
                         "status IN ('held', 'committed', 'released', 'expired')",
                         name: "chk_event_seat_reservation_status"
    add_check_constraint :catalog_event_seat_reservations,
                         "request_fingerprint ~ '^[0-9a-f]{64}$'",
                         name: "chk_event_seat_reservation_fingerprint"
    add_check_constraint :catalog_event_seat_reservations,
                         "(status = 'held' AND committed_at IS NULL AND released_at IS NULL AND expires_at IS NOT NULL) " \
                         "OR (status = 'committed' AND committed_at IS NOT NULL AND released_at IS NULL) " \
                         "OR (status IN ('released', 'expired') AND released_at IS NOT NULL)",
                         name: "chk_event_seat_reservation_status_timestamps"

    reversible do |direction|
      direction.up do
        execute <<~SQL
          CREATE FUNCTION prevent_reserved_event_seat_status_change()
          RETURNS trigger
          LANGUAGE plpgsql
          AS $$
          BEGIN
            IF OLD.status IS DISTINCT FROM NEW.status AND EXISTS (
              SELECT 1 FROM catalog_event_seat_reservations
              WHERE event_seat_id = OLD.id AND status IN ('held', 'committed')
            ) THEN
              RAISE EXCEPTION 'event seat has an active hold or committed reservation';
            END IF;
            RETURN NEW;
          END;
          $$;

          CREATE TRIGGER event_seat_status_reserved
          BEFORE UPDATE OF status ON events_event_seats
          FOR EACH ROW EXECUTE FUNCTION prevent_reserved_event_seat_status_change();
        SQL
      end

      direction.down do
        execute <<~SQL
          DROP TRIGGER IF EXISTS event_seat_status_reserved ON events_event_seats;
          DROP FUNCTION IF EXISTS prevent_reserved_event_seat_status_change();
        SQL
      end
    end
  end
end
