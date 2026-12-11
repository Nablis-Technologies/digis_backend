# frozen_string_literal: true

require "test_helper"

module Events
  module SeatMaps
    class UpdateDraftTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @event_date = @event.event_dates.create!(
          starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        @actor = core_users(:core_admin)
        @geometry = {
          "shapes" => [],
          "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [ { "key" => "a1", "section_key" => "main", "row" => "A", "label" => "1", "x" => 100,
                         "y" => 100 } ]
        }
        result = CreateDraft.call(
          event_date: @event_date, actor: @actor, geometry: @geometry, idempotency_key: SecureRandom.uuid
        )
        assert result.success?, result.error&.message
        @revision = result.value
      end

      test "updates draft geometry and records an audit transition" do
        updated = @geometry.deep_dup
        updated["sections"][0]["label"] = "Orchestra"

        result = Events::SeatMaps::UpdateDraft.call(
          revision: @revision, actor: @actor, geometry: updated, idempotency_key: SecureRandom.uuid
        )

        assert result.success?, result.error&.message
        assert_equal "Orchestra", result.value.reload.geometry.dig("sections", 0, "label")
        assert Core::AuditLog.exists?(action: "events.venue_seat_map_revision.updated", auditable_id: @revision.id)
      end

      test "replaying the same update key does not create another audit transition" do
        key = SecureRandom.uuid
        updated = @geometry.deep_dup
        updated["sections"][0]["label"] = "Orchestra"
        operation = -> do
          Events::SeatMaps::UpdateDraft.call(
            revision: @revision, actor: @actor, geometry: updated, idempotency_key: key
          )
        end

        assert_audit_idempotent(
          operation,
          action: "events.venue_seat_map_revision.updated",
          auditable_type: "Events::VenueSeatMapRevision",
          auditable_id: @revision.id
        )
      end

      test "rejects edits to a published revision" do
        publish_result = Events::SeatMaps::Publish.call(
          revision: @revision, actor: @actor, idempotency_key: SecureRandom.uuid
        )
        assert publish_result.success?, publish_result.error&.message

        result = Events::SeatMaps::UpdateDraft.call(
          revision: @revision, actor: @actor, geometry: @geometry, idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "draft_required", result.error.code
      end

      test "rejects an actor without source-event management authority" do
        result = Events::SeatMaps::UpdateDraft.call(
          revision: @revision, actor: core_users(:attendee), geometry: @geometry,
          idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "unauthorized", result.error.code
      end
    end
  end
end
