# frozen_string_literal: true

require "test_helper"

module Events
  module SeatMaps
    class PublishTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @event_date = @event.event_dates.create!(
          starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        @actor = core_users(:core_admin)
        geometry = {
          "shapes" => [],
          "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [ { "key" => "a1", "section_key" => "main", "row" => "A", "label" => "1", "x" => 100,
                         "y" => 100 } ]
        }
        result = CreateDraft.call(
          event_date: @event_date, actor: @actor, geometry:, idempotency_key: SecureRandom.uuid
        )
        assert result.success?, result.error&.message
        @revision = result.value
      end

      test "publishes a valid draft and records an audit transition" do
        result = Events::SeatMaps::Publish.call(
          revision: @revision, actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.success?, result.error&.message
        assert_predicate result.value.reload, :published?
        assert_not_nil result.value.published_at
        assert Core::AuditLog.exists?(action: "events.venue_seat_map_revision.published", auditable_id: @revision.id)
      end

      test "replaying the same publish key does not duplicate the audit transition" do
        key = SecureRandom.uuid
        operation = -> do
          Events::SeatMaps::Publish.call(revision: @revision, actor: @actor, idempotency_key: key)
        end

        assert_audit_idempotent(
          operation,
          action: "events.venue_seat_map_revision.published",
          auditable_type: "Events::VenueSeatMapRevision",
          auditable_id: @revision.id
        )
      end

      test "rejects publishing invalid persisted geometry" do
        invalid_geometry = @revision.geometry.deep_dup
        invalid_geometry["sections"] << invalid_geometry["sections"].first
        @revision.update_columns(geometry: invalid_geometry)

        result = Events::SeatMaps::Publish.call(
          revision: @revision, actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "invalid_venue_seat_map_revision", result.error.code
        assert_equal "draft", @revision.reload.status
      end

      test "rejects publishing when the actor cannot manage the source event" do
        result = Events::SeatMaps::Publish.call(
          revision: @revision, actor: core_users(:attendee), idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "unauthorized", result.error.code
        assert_equal "draft", @revision.reload.status
      end
    end
  end
end
