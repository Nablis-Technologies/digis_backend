# frozen_string_literal: true

class CreateEventsEventDateSeatMaps < ActiveRecord::Migration[8.1]
  def change
    create_table :events_event_date_seat_maps, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :event_date_id, null: false
      t.uuid :venue_seat_map_revision_id, null: false
      t.string :status, null: false, default: "active"
      t.timestamptz :seat_inventory_frozen_at
      t.timestamps
    end

    add_foreign_key :events_event_date_seat_maps, :events_event_dates,
                    column: :event_date_id, on_delete: :cascade
    add_foreign_key :events_event_date_seat_maps, :events_venue_seat_map_revisions,
                    column: :venue_seat_map_revision_id, on_delete: :restrict
    add_index :events_event_date_seat_maps, :event_date_id
    add_index :events_event_date_seat_maps, :venue_seat_map_revision_id
    add_index :events_event_date_seat_maps, :event_date_id, unique: true,
              where: "status = 'active'",
              name: "index_events_date_seat_maps_on_date_active"
    add_check_constraint :events_event_date_seat_maps,
                         "status IN ('active', 'archived')",
                         name: "chk_events_event_date_seat_maps_status"

    reversible do |direction|
      direction.up do
        execute <<~SQL
          CREATE FUNCTION prevent_frozen_event_date_seat_map_mutation()
          RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN
            IF TG_OP = 'DELETE' THEN
              IF OLD.seat_inventory_frozen_at IS NOT NULL THEN
                RAISE EXCEPTION 'frozen event-date seat map is immutable';
              END IF;
              RETURN OLD;
            END IF;

            IF (OLD.seat_inventory_frozen_at IS NOT NULL AND
                NEW.seat_inventory_frozen_at IS DISTINCT FROM OLD.seat_inventory_frozen_at) OR
               (NEW.seat_inventory_frozen_at IS NOT NULL AND
                ROW(NEW.id, NEW.event_date_id, NEW.venue_seat_map_revision_id, NEW.status)
                IS DISTINCT FROM ROW(OLD.id, OLD.event_date_id, OLD.venue_seat_map_revision_id, OLD.status)) THEN
              RAISE EXCEPTION 'frozen event-date seat map is immutable';
            END IF;
            RETURN NEW;
          END;
          $$;
          CREATE TRIGGER frozen_event_date_seat_map_immutable
          BEFORE UPDATE OR DELETE ON events_event_date_seat_maps
          FOR EACH ROW EXECUTE FUNCTION prevent_frozen_event_date_seat_map_mutation();
        SQL
      end
      direction.down do
        execute "DROP TRIGGER IF EXISTS frozen_event_date_seat_map_immutable ON events_event_date_seat_maps"
        execute "DROP FUNCTION IF EXISTS prevent_frozen_event_date_seat_map_mutation()"
      end
    end
  end
end
