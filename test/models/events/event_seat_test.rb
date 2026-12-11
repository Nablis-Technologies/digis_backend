# frozen_string_literal: true

require "test_helper"

module Events
  class EventSeatTest < ActiveSupport::TestCase
    def setup
      event = events_events(:ready_listing)
      event_date = event.event_dates.create!(
        starts_at: 1.day.from_now,
        ends_at: 1.day.from_now + 2.hours,
        status: "scheduled",
        venue: events_venues(:main_hall)
      )
      venue = events_venues(:main_hall)
      revision = Events::VenueSeatMapRevision.create!(
        venue: venue,
        version: 1,
        status: "published",
        geometry: { "shapes" => [], "sections" => [], "seats" => [] },
        published_at: Time.current
      )
      @snapshot = Events::EventDateSeatMap.create!(
        event_date: event_date,
        venue_seat_map_revision: revision,
        status: "active"
      )
    end

    test "event_seat_key_is_unique_per_snapshot" do
      Events::EventSeat.create!(
        event_date_seat_map: @snapshot,
        seat_key: "main-a-1",
        section_key: "main",
        row_label: "A",
        seat_label: "1",
        x: 100,
        y: 100,
        status: "available"
      )
      duplicate = Events::EventSeat.new(
        event_date_seat_map: @snapshot,
        seat_key: "main-a-1",
        section_key: "main",
        row_label: "A",
        seat_label: "1",
        x: 101,
        y: 100,
        status: "available"
      )

      assert_not duplicate.valid?
      assert duplicate.errors[:seat_key].present?
    end

    test "persisted_seat_identity_and_geometry_cannot_change" do
      seat = create_seat
      seat.assign_attributes(seat_key: "changed-key", section_key: "balcony", x: 200, y: 300)

      assert_not seat.save
      assert seat.errors[:base].present?
    end

    test "direct_seat_destruction_is_reserved_for_snapshot_replacement" do
      seat = create_seat

      assert_not seat.destroy
      assert seat.errors[:base].present?
      assert_predicate seat, :persisted?
    end

    test "database_allows_available_and_blocked_status_changes_after_freeze" do
      seat = create_seat
      Events::EventDateSeatMap.transaction { @snapshot.freeze_inventory!(at: Time.current) }

      seat.update_columns(status: "blocked")
      assert_equal "blocked", seat.reload.status

      seat.update_columns(status: "available")
      assert_equal "available", seat.reload.status
    end

    test "status_rejects_values_other_than_available_and_blocked" do
      seat = create_seat
      seat.status = "held"

      assert_not seat.save
      assert seat.errors[:status].present?
    end

    test "features_allow_only_non_sensitive_boolean_flags" do
      seat = build_seat(features: { "aisle" => true, "accessible" => false })
      assert seat.valid?, seat.errors.full_messages.inspect

      [
        { "phone" => "+251900000000" },
        { "user_id" => "private-id" },
        { "note" => "near the entrance" },
        { "aisle" => { "html" => "<svg/>" } },
        { "unknown" => true }
      ].each do |features|
        seat = build_seat(features:)
        assert_not seat.valid?, "expected #{features.inspect} to be rejected"
        assert seat.errors[:features].present?
      end
    end

    test "database_rejects_features_outside_the_boolean_allowlist" do
      seat = build_seat(features: { "email" => "person@example.test" })

      assert_raises(ActiveRecord::StatementInvalid) do
        Events::EventSeat.insert_all!([ seat.attributes.except("id", "created_at", "updated_at")
                                         .merge("id" => SecureRandom.uuid,
                                                "created_at" => Time.current,
                                                "updated_at" => Time.current) ])
      end
    end

    test "frozen_snapshot_rejects_direct_seat_insert_delete_and_topology_changes" do
      seat = create_seat
      @snapshot.update_columns(seat_inventory_frozen_at: Time.current)
      seat_row = Events::EventSeat.where(id: seat.id)
      changes = [ { x: 200 }, { y: 200 }, { seat_key: "changed" }, { section_key: "other" },
                  { row_label: "B" }, { seat_label: "2" }, { features: { "aisle" => true } },
                  { id: SecureRandom.uuid } ]
      changes.each do |change|
        error = assert_raises(ActiveRecord::StatementInvalid, change.inspect) do
          Events::EventSeat.transaction(requires_new: true) { seat_row.update_all(change) }
        end
        assert_match "persisted event seat identity and geometry are immutable", error.message
      end
      error = assert_raises(ActiveRecord::StatementInvalid) do
        Events::EventSeat.transaction(requires_new: true) { seat_row.delete_all }
      end
      assert_match "frozen event seat topology is immutable", error.message
      error = assert_raises(ActiveRecord::StatementInvalid) do
        Events::EventSeat.transaction(requires_new: true) do
          Events::EventSeat.insert_all!([ build_seat.attributes.except("id", "created_at", "updated_at")
                                         .merge("id" => SecureRandom.uuid,
                                                "created_at" => Time.current, "updated_at" => Time.current) ])
        end
      end
      assert_match "frozen event seat topology is immutable", error.message
    end

    private

    def create_seat(**attributes)
      Events::EventSeat.create!(build_seat(**attributes).attributes.except("id", "created_at", "updated_at"))
    end

    def build_seat(**attributes)
      Events::EventSeat.new({
        event_date_seat_map: @snapshot,
        seat_key: "main-a-#{SecureRandom.hex(3)}",
        section_key: "main",
        row_label: "A",
        seat_label: "1",
        x: 100,
        y: 100,
        status: "available",
        features: {}
      }.merge(attributes))
    end
  end
end
