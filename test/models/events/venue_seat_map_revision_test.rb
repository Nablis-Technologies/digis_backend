# frozen_string_literal: true

require "test_helper"

module Events
  class VenueSeatMapRevisionTest < ActiveSupport::TestCase
    def setup
      @venue = events_venues(:main_hall)
    end

    test "draft_layout_accepts_bounded_supported_geometry" do
      revision = Events::VenueSeatMapRevision.new(
        venue: @venue,
        version: 1,
        status: "draft",
        geometry: {
          "shapes" => [ { "type" => "rectangle", "x" => 0, "y" => 0,
                          "width" => 1000, "height" => 500 } ],
          "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [ { "key" => "main-a-1", "section_key" => "main",
                         "row" => "A", "label" => "1", "x" => 100, "y" => 100 } ]
        }
      )

      assert revision.valid?, revision.errors.full_messages.inspect
    end

    test "saved_draft_can_be_published_once" do
      revision = Events::VenueSeatMapRevision.create!(
        venue: @venue,
        version: 1,
        status: "draft",
        geometry: { "shapes" => [], "sections" => [], "seats" => [] }
      )

      revision.update!(status: "published", published_at: Time.current)

      assert_predicate revision.reload, :published?
    end

    test "published_revision_is_immutable" do
      revision = Events::VenueSeatMapRevision.create!(
        venue: @venue,
        version: 1,
        status: "published",
        geometry: { "shapes" => [], "sections" => [], "seats" => [] },
        published_at: Time.current
      )

      revision.geometry = { "shapes" => [], "sections" => [], "seats" => [] }
      revision.geometry["shapes"] << { "type" => "circle", "x" => 10, "y" => 10, "radius" => 5 }

      assert_not revision.valid?
      assert revision.errors[:base].present?
    end

    test "database_rejects_update_and_delete_of_published_revision" do
      revision = Events::VenueSeatMapRevision.create!(
        venue: @venue, version: 1, status: "published",
        geometry: { "shapes" => [], "sections" => [], "seats" => [] }, published_at: Time.current
      )
      assert_raises(ActiveRecord::StatementInvalid) do
        Events::VenueSeatMapRevision.transaction(requires_new: true) { revision.update_columns(version: 2) }
      end
      assert_raises(ActiveRecord::StatementInvalid) do
        Events::VenueSeatMapRevision.transaction(requires_new: true) do
          Events::VenueSeatMapRevision.where(id: revision.id).delete_all
        end
      end
    end

    test "seat_keys_are_unique_per_revision" do
      revision = Events::VenueSeatMapRevision.new(
        venue: @venue,
        version: 1,
        status: "draft",
        geometry: {
          "shapes" => [],
          "sections" => [ { "key" => "main", "label" => "Main" } ],
          "seats" => [
            { "key" => "main-a-1", "section_key" => "main", "row" => "A", "label" => "1", "x" => 0, "y" => 0 },
            { "key" => "main-a-1", "section_key" => "main", "row" => "A", "label" => "1", "x" => 1, "y" => 0 }
          ]
        }
      )

      assert_not revision.valid?
      assert revision.errors[:geometry].present?
    end

    test "rejects_unknown_svg_and_html_geometry_keys" do
      [ "svg", "html" ].each do |key|
        revision = build_revision(geometry: valid_geometry.merge(key => "<svg><script/></svg>"))

        assert_not revision.valid?, "expected #{key} to be rejected"
        assert revision.errors[:geometry].present?
      end
    end

    test "rejects_nested_unrecognized_geometry_values" do
      geometry = valid_geometry
      geometry["shapes"] = [ {
        "type" => "rectangle", "x" => 0, "y" => 0,
        "width" => 100, "height" => 100,
        "style" => { "fill" => "red", "onclick" => "alert(1)" }
      } ]

      revision = build_revision(geometry: geometry)

      assert_not revision.valid?
      assert revision.errors[:geometry].present?
    end

    test "rejects_out_of_range_polygon_points" do
      geometry = valid_geometry
      geometry["shapes"] = [ {
        "type" => "polygon", "points" => [ [ 0, 0 ], [ 10_001, 5 ], [ 5, 10 ] ]
      } ]

      revision = build_revision(geometry: geometry)

      assert_not revision.valid?
      assert revision.errors[:geometry].present?
    end

    private

    def valid_geometry
      {
        "shapes" => [],
        "sections" => [ { "key" => "main", "label" => "Main" } ],
        "seats" => [ { "key" => "main-a-1", "section_key" => "main",
                       "row" => "A", "label" => "1", "x" => 100, "y" => 100 } ]
      }
    end

    def build_revision(geometry:)
      Events::VenueSeatMapRevision.new(
        venue: @venue,
        version: 2,
        status: "draft",
        geometry:
      )
    end
  end
end
