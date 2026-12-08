# frozen_string_literal: true

class CreateEventsVenueSeatMapRevisions < ActiveRecord::Migration[8.1]
  def up
    create_table :events_venue_seat_map_revisions, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :venue_id, null: false
      t.uuid :source_event_id
      t.uuid :created_by_id
      t.integer :version, null: false
      t.string :status, null: false, default: "draft"
      t.jsonb :geometry, null: false, default: {}
      t.timestamptz :published_at
      t.timestamps
    end

    add_foreign_key :events_venue_seat_map_revisions, :events_venues,
                    column: :venue_id, on_delete: :cascade
    add_foreign_key :events_venue_seat_map_revisions, :events_events,
                    column: :source_event_id, on_delete: :nullify,
                    name: "fk_venue_map_revisions_source_event"
    add_foreign_key :events_venue_seat_map_revisions, :core_users,
                    column: :created_by_id, on_delete: :nullify,
                    name: "fk_venue_map_revisions_creator"
    add_index :events_venue_seat_map_revisions, [ :venue_id, :version ], unique: true,
              name: "index_events_venue_map_revisions_on_venue_and_version"
    add_index :events_venue_seat_map_revisions, [ :venue_id, :status ]
    add_index :events_venue_seat_map_revisions, :source_event_id
    add_index :events_venue_seat_map_revisions, :created_by_id
    add_check_constraint :events_venue_seat_map_revisions,
                         "version > 0",
                         name: "chk_venue_seat_map_revisions_version_positive"
    add_check_constraint :events_venue_seat_map_revisions,
                         "status IN ('draft', 'published')",
                         name: "chk_venue_seat_map_revisions_status"
    add_check_constraint :events_venue_seat_map_revisions,
                         "jsonb_typeof(geometry) = 'object' AND " \
                         "jsonb_array_length(COALESCE(geometry->'shapes', '[]'::jsonb)) <= 1000 AND " \
                         "jsonb_array_length(COALESCE(geometry->'sections', '[]'::jsonb)) <= 1000 AND " \
                         "jsonb_array_length(COALESCE(geometry->'seats', '[]'::jsonb)) <= 10000",
                         name: "chk_venue_seat_map_revisions_geometry_size"

    execute <<~SQL
      CREATE FUNCTION prevent_published_venue_seat_map_revision_mutation()
      RETURNS trigger
      LANGUAGE plpgsql
      AS $$
      BEGIN
        IF OLD.status = 'published' THEN
          RAISE EXCEPTION 'published venue seat map revisions are immutable';
        END IF;
        RETURN COALESCE(NEW, OLD);
      END;
      $$;

      CREATE TRIGGER venue_seat_map_revision_immutable
      BEFORE UPDATE OR DELETE ON events_venue_seat_map_revisions
      FOR EACH ROW EXECUTE FUNCTION prevent_published_venue_seat_map_revision_mutation();
    SQL
  end

  def down
    execute <<~SQL
      DROP TRIGGER IF EXISTS venue_seat_map_revision_immutable
        ON events_venue_seat_map_revisions;
      DROP FUNCTION IF EXISTS prevent_published_venue_seat_map_revision_mutation();
    SQL
    drop_table :events_venue_seat_map_revisions
  end
end
