# frozen_string_literal: true

require "test_helper"

module Events
  class EventDateSeatMapTest < ActiveSupport::TestCase
    def setup
      @event = events_events(:ready_listing)
      @venue = events_venues(:main_hall)
      @event_date = @event.event_dates.create!(
        starts_at: 1.day.from_now,
        ends_at: 1.day.from_now + 2.hours,
        status: "scheduled",
        venue: @venue
      )
    end

    test "event_date_map_requires_published_revision" do
      revision = Events::VenueSeatMapRevision.new(
        venue: @venue,
        version: 1,
        status: "draft",
        geometry: { "shapes" => [], "sections" => [], "seats" => [] }
      )
      map = Events::EventDateSeatMap.new(
        event_date: @event_date,
        venue_seat_map_revision: revision,
        status: "active"
      )

      assert_not map.valid?
      assert map.errors[:venue_seat_map_revision].present?
    end

    test "snapshot_exposes_a_freeze_marker" do
      assert Events::EventDateSeatMap.column_names.include?("seat_inventory_frozen_at")
    end

    test "storage_seam_creates_the_first_active_snapshot_with_physical_seats" do
      revision = published_revision(version: 1, seat: { key: "a1", label: "1", x: 10, y: 20 })
      map = Events::EventDateSeatMap.replace_snapshot!(event_date: @event_date, revision:)

      assert_equal "active", map.status
      assert_equal revision.id, map.venue_seat_map_revision_id
      assert_equal [ "a1" ], map.event_seats.pluck(:seat_key)
    end

    test "snapshot_seats_are_derived_from_the_published_revision" do
      revision = Events::VenueSeatMapRevision.create!(
        venue: @venue, version: 1, status: "published", published_at: Time.current,
        geometry: {
          "shapes" => [], "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [ { "key" => "a1", "section_key" => "main", "row" => "A", "label" => "1",
                         "x" => 10, "y" => 20 } ]
        }
      )

      map = Events::EventDateSeatMap.replace_snapshot!(event_date: @event_date, revision:)

      assert_equal [ "a1" ], map.event_seats.pluck(:seat_key)
      assert_equal "main", map.event_seats.sole.section_key
    end

    test "freeze is transactional and preserves the first hold time" do
      map = Events::EventDateSeatMap.create!(event_date: @event_date,
                                              venue_seat_map_revision: published_revision(version: 1))
      first = Time.current.change(usec: 0)
      Events::EventDateSeatMap.transaction(requires_new: true) do
        map.freeze_inventory!(at: first)
        assert_equal first, map.seat_inventory_frozen_at
        raise ActiveRecord::Rollback
      end
      assert_nil map.reload.seat_inventory_frozen_at

      stale_map = Events::EventDateSeatMap.find(map.id)
      Events::EventDateSeatMap.transaction { map.freeze_inventory!(at: first) }
      Events::EventDateSeatMap.transaction { stale_map.freeze_inventory!(at: first + 1.hour) }
      assert_equal first, stale_map.seat_inventory_frozen_at
      assert_equal first, map.reload.seat_inventory_frozen_at
    end

    test "freeze rejects a missing timestamp without freezing inventory" do
      map = Events::EventDateSeatMap.create!(event_date: @event_date,
                                            venue_seat_map_revision: published_revision(version: 1))

      assert_raises(ArgumentError) do
        Events::EventDateSeatMap.transaction { map.freeze_inventory!(at: nil) }
      end
      assert_nil map.reload.seat_inventory_frozen_at
    end

    test "direct_map_state_mutations_require_catalog_configuration" do
      map = Events::EventDateSeatMap.create!(event_date: @event_date,
                                              venue_seat_map_revision: published_revision(version: 1))
      other_date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                               status: "scheduled", venue: @venue)
      revision = published_revision(version: 2)

      assert_not map.update(status: "archived")
      assert map.errors[:status].present? || map.errors[:base].present?
      assert_not map.update(event_date: other_date)
      assert map.errors[:event_date].present? || map.errors[:base].present?
      assert_not map.update(venue_seat_map_revision: revision)
      assert_equal "active", map.reload.status
      assert_equal @event_date.id, map.event_date_id
    end


    test "replacement removes old seats atomically and rejects a frozen map" do
      original_revision = published_revision(version: 1, seat: { key: "old", label: "1", x: 1, y: 1 })
      original = Events::EventDateSeatMap.replace_snapshot!(event_date: @event_date, revision: original_revision)
      revision = published_revision(version: 2, seat: { key: "new", label: "2", x: 2, y: 2 })
      replacement = Events::EventDateSeatMap.replace_snapshot!(event_date: @event_date, revision:)
      assert_equal original.id, replacement.id
      assert_equal "active", original.reload.status
      assert_equal revision.id, replacement.venue_seat_map_revision_id
      assert_equal [ "new" ], replacement.event_seats.pluck(:seat_key)
      Events::EventDateSeatMap.transaction do
        invalid_revision = Events::VenueSeatMapRevision.new(
          venue: @venue, version: 3, status: "published", published_at: Time.current,
          geometry: { "shapes" => [], "sections" => [], "seats" => [ {} ] }
        )
        assert_raises(Core::Error) do
          Events::EventDateSeatMap.replace_snapshot!(event_date: @event_date, revision: invalid_revision)
        end
        assert_equal original.id, Events::EventDateSeatMap.active.find_by!(event_date: @event_date).id
        assert_equal [ "new" ], replacement.event_seats.pluck(:seat_key)
      end
      Events::EventDateSeatMap.transaction { replacement.freeze_inventory!(at: Time.current) }
      assert_raises(Core::Error) do
        Events::EventDateSeatMap.replace_snapshot!(event_date: @event_date, revision:)
      end
      assert_equal [ "new" ], replacement.event_seats.reload.pluck(:seat_key)
    end


    test "frozen_snapshot_rejects_direct_topology_changes_and_unfreeze" do
      map = Events::EventDateSeatMap.create!(event_date: @event_date,
                                            venue_seat_map_revision: published_revision(version: 1))
      other_date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                               status: "scheduled")
      other_revision = published_revision(version: 2)
      map.update_columns(seat_inventory_frozen_at: Time.current)
      snapshot_row = Events::EventDateSeatMap.where(id: map.id)

      [ { event_date_id: other_date.id }, { venue_seat_map_revision_id: other_revision.id },
        { status: "archived" }, { seat_inventory_frozen_at: nil },
        { seat_inventory_frozen_at: 1.day.from_now }, { id: SecureRandom.uuid } ].each do |change|
        error = assert_raises(ActiveRecord::StatementInvalid, change.inspect) do
          Events::EventDateSeatMap.transaction(requires_new: true) { snapshot_row.update_all(change) }
        end
        assert_match "frozen event-date seat map is immutable", error.message
      end
      error = assert_raises(ActiveRecord::StatementInvalid) do
        Events::EventDateSeatMap.transaction(requires_new: true) { snapshot_row.delete_all }
      end
      assert_match "frozen event-date seat map is immutable", error.message
    end

    test "direct freeze cannot simultaneously switch the snapshot revision" do
      map = Events::EventDateSeatMap.create!(event_date: @event_date,
                                            venue_seat_map_revision: published_revision(version: 1))
      other_revision = published_revision(version: 2)

      error = assert_raises(ActiveRecord::StatementInvalid) do
        Events::EventDateSeatMap.transaction(requires_new: true) do
          map.update_columns(seat_inventory_frozen_at: Time.current, venue_seat_map_revision_id: other_revision.id)
        end
      end
      assert_match "frozen event-date seat map is immutable", error.message
      assert_nil map.reload.seat_inventory_frozen_at
    end

    test "snapshot_identity_and_status_are_immutable_after_freeze" do
      revision = published_revision(version: 1)
      replacement_revision = published_revision(version: 2)
      replacement_date = @event.event_dates.create!(
        starts_at: 2.days.from_now,
        ends_at: 2.days.from_now + 2.hours,
        status: "scheduled"
      )
      map = Events::EventDateSeatMap.create!(
        event_date: @event_date,
        venue_seat_map_revision: revision,
        status: "active"
      )
      Events::EventDateSeatMap.transaction { map.freeze_inventory!(at: Time.current) }
      map.assign_attributes(
        event_date: replacement_date,
        venue_seat_map_revision: replacement_revision,
        status: "archived"
      )

      assert_not map.save
      assert map.errors[:base].present?
    end

    private

    def published_revision(version:, seat: nil)
      sections = seat ? [ { "key" => "main", "label" => "Main" } ] : []
      seats = seat ? [ seat.slice(:key, :label, :x, :y).merge("section_key" => "main", "row" => "A")
                            .transform_keys(&:to_s) ] : []
      Events::VenueSeatMapRevision.create!(
        venue: @venue,
        version:,
        status: "published",
        geometry: { "shapes" => [], "sections" => sections, "seats" => seats },
        published_at: Time.current
      )
    end
  end
end
