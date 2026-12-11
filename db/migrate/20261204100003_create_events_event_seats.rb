# frozen_string_literal: true

class CreateEventsEventSeats < ActiveRecord::Migration[8.1]
  def change
    create_table :events_event_seats, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :event_date_seat_map_id, null: false
      t.string :seat_key, null: false
      t.string :section_key, null: false
      t.string :row_label, null: false
      t.string :seat_label, null: false
      t.integer :x, null: false
      t.integer :y, null: false
      t.jsonb :features, null: false, default: {}
      t.string :status, null: false, default: "available"
      t.timestamps
    end

    add_foreign_key :events_event_seats, :events_event_date_seat_maps,
                    column: :event_date_seat_map_id, on_delete: :cascade
    add_index :events_event_seats, [ :event_date_seat_map_id, :seat_key ], unique: true,
              name: "index_events_event_seats_on_map_and_seat_key"
    add_index :events_event_seats, [ :event_date_seat_map_id, :section_key ]
    add_index :events_event_seats, [ :event_date_seat_map_id, :status ]
    add_check_constraint :events_event_seats,
                         "x BETWEEN 0 AND 10000 AND y BETWEEN 0 AND 10000",
                         name: "chk_events_event_seats_coordinates"
    add_check_constraint :events_event_seats,
                         "status IN ('available', 'blocked')",
                         name: "chk_events_event_seats_status"
    add_check_constraint :events_event_seats,
                         "jsonb_typeof(features) = 'object' AND " \
                         "(features - 'aisle' - 'accessible') = '{}'::jsonb AND " \
                         "(NOT (features ? 'aisle') OR jsonb_typeof(features->'aisle') = 'boolean') AND " \
                         "(NOT (features ? 'accessible') OR jsonb_typeof(features->'accessible') = 'boolean')",
                         name: "chk_events_event_seats_features_object"

    reversible do |direction|
      direction.up do
        execute <<~SQL
          CREATE FUNCTION prevent_event_seat_topology_mutation()
          RETURNS trigger
          LANGUAGE plpgsql
          AS $$
          DECLARE
            map_id uuid;
            frozen_at timestamptz;
          BEGIN
            IF TG_OP = 'UPDATE' THEN
              IF ROW(NEW.id, NEW.event_date_seat_map_id, NEW.seat_key, NEW.section_key,
                     NEW.row_label, NEW.seat_label, NEW.x, NEW.y, NEW.features)
                 IS DISTINCT FROM
                 ROW(OLD.id, OLD.event_date_seat_map_id, OLD.seat_key, OLD.section_key,
                     OLD.row_label, OLD.seat_label, OLD.x, OLD.y, OLD.features) THEN
                RAISE EXCEPTION 'persisted event seat identity and geometry are immutable';
              END IF;
              RETURN NEW;
            END IF;

            map_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.event_date_seat_map_id ELSE NEW.event_date_seat_map_id END;
            -- A shared row lock conflicts with the freeze update, even for direct SQL writes.
            SELECT seat_inventory_frozen_at INTO frozen_at
              FROM events_event_date_seat_maps WHERE id = map_id FOR SHARE;
            IF frozen_at IS NOT NULL THEN
              RAISE EXCEPTION 'frozen event seat topology is immutable';
            END IF;
            IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
            RETURN NEW;
          END;
          $$;

          CREATE TRIGGER event_seat_topology_immutable
          BEFORE INSERT OR UPDATE OR DELETE ON events_event_seats
          FOR EACH ROW EXECUTE FUNCTION prevent_event_seat_topology_mutation();
        SQL
      end

      direction.down do
        execute <<~SQL
          DROP TRIGGER IF EXISTS event_seat_topology_immutable ON events_event_seats;
          DROP FUNCTION IF EXISTS prevent_event_seat_topology_mutation();
        SQL
      end
    end
  end
end
