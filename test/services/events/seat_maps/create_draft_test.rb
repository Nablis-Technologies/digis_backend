# frozen_string_literal: true

require "test_helper"

module Events
  module SeatMaps
    class CreateDraftTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @event_date = @event.event_dates.create!(
          starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        @actor = core_users(:super_admin)
        @geometry = {
          "shapes" => [],
          "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [ { "key" => "a1", "section_key" => "main", "row" => "A", "label" => "1", "x" => 100, "y" => 100 } ]
        }
      end

      test "creates_a_source_event_scoped_draft_with_the_next_venue_version" do
        first = CreateDraft.call(event_date: @event_date, actor: @actor, geometry: @geometry,
          idempotency_key: SecureRandom.uuid)
        second = CreateDraft.call(event_date: @event_date, actor: @actor, geometry: @geometry.merge(
          "seats" => [ { "key" => "a2", "section_key" => "main", "row" => "A", "label" => "2", "x" => 200,
                         "y" => 100 } ]
        ), idempotency_key: SecureRandom.uuid)

        assert first.success?, first.error&.message
        assert second.success?, second.error&.message
        assert_equal 1, first.value.version
        assert_equal 2, second.value.version
        assert_equal @event.id, first.value.source_event_id
        assert_equal @actor.id, first.value.created_by_id
        assert_equal "draft", first.value.status
      end

      test "replaying_the_same_create_key_is_idempotent_for_revision_and_audit" do
        row_key = SecureRandom.uuid
        row_operation = -> do
          CreateDraft.call(event_date: @event_date, actor: @actor, geometry: @geometry, idempotency_key: row_key)
        end
        assert_idempotent(row_operation, counter: -> { Events::VenueSeatMapRevision.where(source_event_id: @event.id).count })

        audit_key = SecureRandom.uuid
        revision_id = nil
        audit_operation = -> do
          CreateDraft.call(event_date: @event_date, actor: @actor, geometry: @geometry, idempotency_key: audit_key)
            .tap { |result| revision_id ||= result.value&.id }
        end
        assert_audit_idempotent(
          audit_operation,
          action: "events.venue_seat_map_revision.created",
          auditable_type: "Events::VenueSeatMapRevision",
          auditable_id: -> { revision_id }
        )
      end

      test "reusing_a_create_key_for_different_geometry_conflicts" do
        key = SecureRandom.uuid
        first = CreateDraft.call(event_date: @event_date, actor: @actor, geometry: @geometry, idempotency_key: key)
        changed = CreateDraft.call(
          event_date: @event_date, actor: @actor,
          geometry: @geometry.merge("sections" => [ { "key" => "vip", "label" => "VIP" } ]),
          idempotency_key: key
        )

        assert first.success?, first.error&.message
        assert changed.failure?
        assert_equal "idempotency_conflict", changed.error.code
      end

      test "rejects_a_user_who_cannot_manage_the_source_event" do
        result = CreateDraft.call(event_date: @event_date, actor: core_users(:attendee), geometry: @geometry,
          idempotency_key: SecureRandom.uuid)

        assert result.failure?
        assert_equal "unauthorized", result.error.code
      end

      test "rejects_an_event_date_without_a_venue" do
        date = @event.event_dates.create!(starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours,
                                         status: "scheduled")
        result = CreateDraft.call(event_date: date, actor: @actor, geometry: @geometry,
          idempotency_key: SecureRandom.uuid)

        assert result.failure?
        assert_equal "event_date_not_found", result.error.code
      end
    end
  end
end
