# frozen_string_literal: true

require "test_helper"

module Events
  class VenueSeatMapRevisionsTest < ActionDispatch::IntegrationTest
    include Core::AuthTestHelpers

    setup do
      @event = events_events(:ready_listing)
      @event_date = @event.event_dates.create!(
        starts_at: 2.days.from_now,
        ends_at: 2.days.from_now + 2.hours,
        status: "scheduled",
        venue: events_venues(:main_hall)
      )
      @geometry = {
        shapes: [],
        sections: [ { key: "main", label: "Main" } ],
        seats: [ { key: "a1", section_key: "main", row: "A", label: "1", x: 100, y: 100 } ]
      }
    end

    test "organizer_can_create_and_publish_a_venue_map_revision_for_an_event_date" do
      post revisions_path,
           params: { geometry: @geometry },
           headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid),
           as: :json

      assert_response :created
      revision = Events::VenueSeatMapRevision.find(response.parsed_body.dig("data", "id"))
      assert_equal events_venues(:main_hall).id, revision.venue_id
      assert_equal @event.id, revision.source_event_id
      assert_equal core_users(:core_admin).id, revision.created_by_id
      assert_equal "draft", revision.status

      updated_geometry = @geometry.deep_dup
      updated_geometry[:sections][0][:label] = "Orchestra"
      patch "#{revisions_path}/#{revision.id}",
            params: { geometry: updated_geometry },
            headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :ok
      assert_equal "Orchestra", revision.reload.geometry.dig("sections", 0, "label")

      post publish_path(revision),
           params: {},
           headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid),
           as: :json

      assert_response :ok
      assert_predicate revision.reload, :published?
      assert_not_nil revision.published_at
    end

    test "a manager of another event at the same venue cannot edit or publish a draft" do
      other_event = events_events(:draft_concert)
      manager = core_users(:support)
      Organizations::Membership.create!(
        user: manager, organization_id: @event.organization_id, role: "admin", status: "active"
      )
      revision = Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall), source_event: other_event, created_by: core_users(:super_admin),
        version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
        status: "draft", geometry: @geometry.deep_stringify_keys
      )
      headers = auth_headers_for(manager)

      get revisions_path, headers:, as: :json
      assert_response :ok
      rows = response.parsed_body.fetch("data")
      assert_not_includes rows.map { |row| row.fetch("id") }, revision.id
      assert rows.all? { |row| !row.key?("geometry") }

      patch "#{revisions_path}/#{revision.id}",
            params: { geometry: @geometry },
            headers: headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json
      assert_response :not_found

      post publish_path(revision),
           params: {},
           headers: headers.merge("Idempotency-Key" => SecureRandom.uuid),
           as: :json
      assert_response :not_found
      assert_equal "draft", revision.reload.status
    end

    test "replaying publish over HTTP does not duplicate the audit record" do
      post revisions_path,
           params: { geometry: @geometry },
           headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid),
           as: :json
      assert_response :created
      revision = Events::VenueSeatMapRevision.find(response.parsed_body.dig("data", "id"))
      key = SecureRandom.uuid

      Prosopite.pause do
        2.times do
          post publish_path(revision), params: {}, headers: owner_headers.merge("Idempotency-Key" => key), as: :json
          assert_response :ok
        end
      end

      assert_equal 1, Core::AuditLog.where(
        action: "events.venue_seat_map_revision.published", auditable_id: revision.id
      ).count
    end

    test "missing_idempotency_key_returns_400_for_map_creation" do
      post revisions_path,
           params: { geometry: @geometry },
           headers: owner_headers,
           as: :json

      assert_response :bad_request
      assert_equal "missing_idempotency_key", JSON.parse(response.body)["code"]
    end

    test "map geometry must be a JSON object" do
      post revisions_path,
           params: { geometry: "not-an-object" },
           headers: owner_headers.merge("Idempotency-Key" => SecureRandom.uuid),
           as: :json

      assert_response :unprocessable_entity
      assert_equal "invalid_geometry", response.parsed_body.fetch("code")
      assert_empty Events::VenueSeatMapRevision.where(source_event_id: @event.id)
    end

    private

    def revisions_path
      "/events/#{@event.id}/event_dates/#{@event_date.id}/venue_seat_map_revisions"
    end

    def publish_path(revision)
      "#{revisions_path}/#{revision.id}/publish"
    end

    def auth_headers_for(user)
      token = Core::TokenService.issue(Core::TokenService.access_token_payload(user))
      { "Authorization" => "Bearer #{token}" }
    end
  end
end
