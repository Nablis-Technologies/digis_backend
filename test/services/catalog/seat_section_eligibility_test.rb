# frozen_string_literal: true

require "test_helper"

module Catalog
  class SeatSectionEligibilityTest < ActiveSupport::TestCase
    setup do
      @event = events_events(:ready_listing)
      @date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                         venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: @date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
    end

    test "overlapping_product_windows_cannot_share_a_seat_section" do
      assert defined?(Catalog::SeatSectionEligibility), "eligibility service must exist"
      first = mapping("First", 1.hour.ago, 2.hours.from_now)
      second = mapping("Second", 1.hour.from_now, 3.hours.from_now)
      result = Catalog::SeatSectionEligibility.call(event_date: @date, mappings: [ first, second ])
      assert result.failure?
      assert_equal "seat_product_eligibility_overlap", result.error.code
    end

    test "adjacent sales windows can share a section" do
      assert defined?(Catalog::SeatSectionEligibility), "eligibility service must exist"
      boundary = 1.hour.from_now
      first = mapping("First", 1.hour.ago, boundary)
      second = mapping("Second", boundary, 3.hours.from_now)
      result = Catalog::SeatSectionEligibility.call(event_date: @date, mappings: [ first, second ])
      assert result.success?, result.error&.message
      assert_equal 2, result.value.size
    end

    test "open ended windows overlap and invalid mappings are rejected" do
      first = mapping("First", nil, nil)
      second = mapping("Second", 1.day.from_now, nil)
      result = Catalog::SeatSectionEligibility.call(event_date: @date, mappings: [ first, second ])
      assert_equal "seat_product_eligibility_overlap", result.error.code
      first.section_key = "missing"
      result = Catalog::SeatSectionEligibility.call(event_date: @date, mappings: [ first ])
      assert_equal "invalid_seat_product_eligibility", result.error.code
    end

    test "duplicate mappings are rejected" do
      first = mapping("First", nil, nil)
      duplicate = Catalog::SeatSectionProduct.new(product_access_id: first.product_access_id, section_key: "main")
      result = Catalog::SeatSectionEligibility.call(event_date: @date, mappings: [ first, duplicate ])
      assert_equal "invalid_seat_product_eligibility", result.error.code
    end

    test "validates proposed assigned mode before the access row is updated" do
      product = Catalog::Products::CreateDraft.call(
        event: @event, actor: core_users(:super_admin),
        product_attributes: { name: "Pending assigned ticket", type: "ticket" },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
      access = Catalog::ProductAccess.create!(event_product: product, event_date: @date, type: "venue")
      mapping = Catalog::SeatSectionProduct.new(product_access: access, section_key: "main")

      result = Catalog::SeatSectionEligibility.call(
        event_date: @date, mappings: [ mapping ], section_keys: [ "main" ],
        seating_modes: { access.id => "assigned_seating" }
      )

      assert result.success?, result.error&.message
      assert_equal [ mapping ], result.value
    end

    test "eligibility_is_configuration_validation_without_an_at_argument" do
      keyword_names = Catalog::SeatSectionEligibility.instance_method(:initialize).parameters.map(&:last)
      assert_not_includes keyword_names, :at
    end

    private

    def mapping(name, start_at, end_at)
      product = Catalog::Products::CreateDraft.call(
        event: @event, actor: core_users(:super_admin),
        product_attributes: { name:, type: "ticket", sales_start_at: start_at, sales_end_at: end_at },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
      access = Catalog::ProductAccess.create!(event_product: product, event_date: @date, type: "venue",
        seating_mode: "assigned_seating")
      Catalog::SeatSectionProduct.new(product_access: access, section_key: "main")
    end
  end
end
