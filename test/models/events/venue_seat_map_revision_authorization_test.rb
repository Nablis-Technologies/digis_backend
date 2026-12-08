# frozen_string_literal: true

require "test_helper"

module Events
  class VenueSeatMapRevisionAuthorizationTest < ActiveSupport::TestCase
    test "revision stores_optional_source_event_and_creator_for_draft_authorization" do
      assert_includes Events::VenueSeatMapRevision.column_names, "source_event_id"
      assert_includes Events::VenueSeatMapRevision.column_names, "created_by_id"

      draft = Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall),
        version: 1,
        source_event: events_events(:ready_listing),
        created_by: core_users(:attendee),
        status: "draft",
        geometry: { "shapes" => [], "sections" => [], "seats" => [] }
      )

      assert_equal events_events(:ready_listing).id, draft.source_event_id
      assert_equal core_users(:attendee).id, draft.created_by_id
    end
  end
end
