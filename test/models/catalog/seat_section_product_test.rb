# frozen_string_literal: true

require "test_helper"

module Catalog
  class SeatSectionProductTest < ActiveSupport::TestCase
    test "section_product_mapping_is_event_scoped" do
      event = events_events(:ready_listing)
      date = event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                       venue: events_venues(:main_hall))
      other_date = event.event_dates.create!(starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours,
                                             venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
      Events::EventDateSeatMap.create!(event_date: other_date, venue_seat_map_revision: revision)
      product = create_ticket_product(event)
      other_access = Catalog::ProductAccess.create!(event_product: product, event_date: other_date, type: "venue",
        seating_mode: "assigned_seating")
      invalid_mapping = Catalog::SeatSectionProduct.new(product_access: other_access, section_key: "main")
      assert_not invalid_mapping.valid?
      assert invalid_mapping.errors[:section_key].present?
      access = Catalog::ProductAccess.create!(event_product: product, event_date: date, type: "venue",
        seating_mode: "assigned_seating")
      mapping = Catalog::SeatSectionProduct.new(product_access: access, section_key: "main")
      assert mapping.valid?, mapping.errors.full_messages.join(", ")
      mapping.save!
      assert_not Catalog::SeatSectionProduct.new(product_access: access, section_key: "main").valid?
    end

    test "non_ticket_products_cannot_map_assigned_seats" do
      event = events_events(:ready_listing)
      date = event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                       venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
      product = Catalog::EventProduct.create!(event: event, name: "Shirt", type: "merchandise", status: "draft",
        inventory_mode: "unlimited")

      access = Catalog::ProductAccess.new(event_product: product, event_date: date, type: "venue",
        seating_mode: "assigned_seating")

      assert_not access.valid?
      assert access.errors[:seating_mode].present?
    end

    test "draft_ticket_products_can_be_configured_before_activation" do
      event = events_events(:ready_listing)
      date = event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                       venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
      product = create_ticket_product(event)
      access = Catalog::ProductAccess.create!(event_product: product, event_date: date, type: "venue",
        seating_mode: "assigned_seating")

      mapping = Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")

      assert_equal "draft", product.status
      assert_predicate mapping, :persisted?
    end

    test "persisted_mappings_reject_overlapping_ticket_sale_windows" do
      event = events_events(:ready_listing)
      date = event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                       venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
      first = mapping_for(event, date, "First", 1.hour.ago, 2.hours.from_now)
      second = mapping_for(event, date, "Second", 1.hour.from_now, 3.hours.from_now)
      first.save!

      assert_not second.save
      assert second.errors[:section_key].present? || second.errors[:base].present?
    end

    test "mapped_product_access_cannot_move_to_a_different_event_date" do
      event = events_events(:ready_listing)
      date = event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                       venue: events_venues(:main_hall))
      other_date = event.event_dates.create!(starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours,
                                             venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
      Events::EventDateSeatMap.create!(event_date: other_date, venue_seat_map_revision: revision)
      product = create_ticket_product(event)
      access = Catalog::ProductAccess.create!(event_product: product, event_date: date, type: "venue",
        seating_mode: "assigned_seating")
      Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")

      assert_not access.update(event_date: other_date)
      assert access.errors[:event_date].present?
      assert_equal date.id, access.reload.event_date_id
    end

    private

    def create_ticket_product(event)
      Catalog::Products::CreateDraft.call(
        event:, actor: core_users(:super_admin),
        product_attributes: { name: "Seat ticket #{SecureRandom.hex(4)}", type: "ticket" },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
    end

    def mapping_for(event, date, name, start_at, end_at)
      product = Catalog::Products::CreateDraft.call(
        event:, actor: core_users(:super_admin),
        product_attributes: { name:, type: "ticket", sales_start_at: start_at, sales_end_at: end_at },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
      access = Catalog::ProductAccess.create!(event_product: product, event_date: date, type: "venue",
        seating_mode: "assigned_seating")
      Catalog::SeatSectionProduct.new(product_access: access, section_key: "main")
    end
  end
end
