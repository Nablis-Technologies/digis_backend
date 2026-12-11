# frozen_string_literal: true

require "test_helper"

module Catalog
  class EventProductTest < ActiveSupport::TestCase
    setup do
      @event = events_events(:ready_listing)
    end

    test "type allowlist rejects unknown types" do
      product = Catalog::EventProduct.new(event: @event, name: "X", type: "bogus")
      assert product.invalid?
      assert_includes product.errors[:type], "is not included in the list"
    end

    test "inheritance_column is disabled so type is a plain attribute" do
      assert Catalog::EventProduct.inheritance_column.blank?
      product = Catalog::EventProduct.new(event: @event, name: "X", type: "ticket")
      assert_equal "ticket", product.type
    end

    test "min_per_order must be at least 1" do
      product = Catalog::EventProduct.new(event: @event, name: "X", type: "ticket", min_per_order: 0)
      assert product.invalid?
      assert_includes product.errors[:min_per_order], "must be greater than or equal to 1"
    end

    test "max_per_order must be greater than or equal to min_per_order" do
      product = Catalog::EventProduct.new(
        event: @event, name: "X", type: "ticket", min_per_order: 3, max_per_order: 2
      )
      assert product.invalid?
      assert_includes product.errors[:max_per_order], "must be greater than or equal to min_per_order"
    end

    test "sales_end_at must be after sales_start_at" do
      product = Catalog::EventProduct.new(
        event: @event, name: "X", type: "ticket",
        sales_start_at: 2.days.from_now, sales_end_at: 1.day.from_now
      )
      assert product.invalid?
      assert_includes product.errors[:sales_end_at], "must be after sales_start_at"
    end

    test "ticket products require a ticket type" do
      product = Catalog::EventProduct.new(event: @event, name: "VIP", type: "ticket")
      assert product.invalid?
      assert_includes product.errors[:ticket_type], "must be present for ticket products"
    end

    test "non-ticket products must not have a ticket type" do
      ticket = create_ticket_product
      merch = Catalog::EventProduct.new(event: @event, name: "Shirt", type: "merchandise")
      merch.ticket_type = ticket.ticket_type
      assert merch.invalid?
      assert_includes merch.errors[:ticket_type], "must not be present for non-ticket products"
    end

    test "a ticket product with a ticket type is valid" do
      product = create_ticket_product
      assert product.valid?
      assert_equal "ticket", product.type
      assert product.ticket_type.persisted?
    end

    test "mapped_ticket_sales_window_cannot_change_but_unmapped_window_can" do
      date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                        venue: events_venues(:main_hall))
      revision = Events::VenueSeatMapRevision.create!(venue: events_venues(:main_hall), version: 1,
        status: "published", published_at: Time.current, geometry: { "shapes" => [], "sections" => [], "seats" => [] })
      map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
      map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
      start_at = 1.hour.from_now
      product = Catalog::Products::CreateDraft.call(
        event: @event, actor: core_users(:super_admin),
        product_attributes: { name: "Mapped ticket", type: "ticket", sales_start_at: start_at,
                              sales_end_at: 3.hours.from_now },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
      access = Catalog::ProductAccess.create!(event_product: product, event_date: date, type: "venue",
        seating_mode: "assigned_seating")
      mapping = Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")

      assert_not product.update(sales_start_at: start_at - 30.minutes)
      assert product.errors[:sales_start_at].present? || product.errors[:base].present?

      mapping.destroy!
      assert product.update(sales_start_at: start_at - 30.minutes), product.errors.full_messages.join(", ")
    end

    private

    def create_ticket_product
      Catalog::Products::CreateDraft.call(
        event: @event,
        actor: core_users(:super_admin),
        product_attributes: { name: "VIP", type: "ticket" },
        ticket_type_attributes: {
          audience: "public", approval_mode: "automatic", date_selection: "fixed",
          admissions_per_unit: 1
        },
        inventory_configuration: { mode: "unlimited" }
      ).value
    end
  end
end
