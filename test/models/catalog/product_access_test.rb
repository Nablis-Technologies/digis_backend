# frozen_string_literal: true

require "test_helper"

module Catalog
  class ProductAccessTest < ActiveSupport::TestCase
    setup do
      @event = events_events(:ready_listing)
      @date = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                        ends_at: 1.day.from_now + 4.hours,
                                        venue: events_venues(:main_hall))
      @product = Catalog::EventProduct.create!(event: @event, name: "Test Pass",
                                                type: "merchandise", status: "draft",
                                                inventory_mode: "unlimited")
    end

    test "venue_access_defaults_to_general_admission" do
      access = Catalog::ProductAccess.new(event_product: @product, event_date: @date, type: "venue")
      assert_respond_to access, :seating_mode
      assert_equal "general_admission", access.seating_mode
    end

    test "non_venue_access_has_no_seating_mode" do
      access = Catalog::ProductAccess.new(event_product: @product, event_date: @date, type: "parking")
      assert_respond_to access, :seating_mode
      assert_nil access.seating_mode
      access.seating_mode = "general_admission"
      assert_not access.valid?
    end

    test "assigned_mode_requires_event_date_map" do
      access = Catalog::ProductAccess.new(event_product: @product, event_date: @date, type: "venue")
      assert_respond_to access, :seating_mode=
      access.seating_mode = "assigned_seating"
      assert_not access.valid?
      assert access.errors[:seating_mode].present?
    end

    test "assigned_mode_requires_a_ticket_product" do
      revision = Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall), version: 1, status: "published", published_at: Time.current,
        geometry: { "shapes" => [], "sections" => [], "seats" => [] }
      )
      Events::EventDateSeatMap.create!(event_date: @date, venue_seat_map_revision: revision)

      access = Catalog::ProductAccess.new(
        event_product: @product, event_date: @date, type: "venue", seating_mode: "assigned_seating"
      )

      assert_not access.valid?
      assert access.errors[:seating_mode].present?
    end

    test "assigned_seating_cannot_switch_to_general_admission_after_the_first_hold" do
      ticket = Catalog::Products::CreateDraft.call(
        event: @event,
        actor: core_users(:super_admin),
        product_attributes: { name: "Frozen assigned pass", type: "ticket" },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: 1 },
        inventory_configuration: { mode: "unlimited" }
      ).value
      revision = Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall), version: 1, status: "published", published_at: Time.current,
        geometry: { "shapes" => [], "sections" => [], "seats" => [] }
      )
      map = Events::EventDateSeatMap.create!(event_date: @date, venue_seat_map_revision: revision)
      access = Catalog::ProductAccess.create!(event_product: ticket, event_date: @date, type: "venue",
        seating_mode: "assigned_seating")
      Events::EventDateSeatMap.transaction { map.freeze_inventory!(at: Time.current) }

      assert_not access.update(seating_mode: "general_admission")
      assert access.errors[:seating_mode].present?
      assert_equal "assigned_seating", access.reload.seating_mode
    end

    test "database enforces seating mode by access type" do
      venue = Catalog::ProductAccess.create!(event_product: @product, event_date: @date, type: "venue")
      [ nil, "other" ].each do |mode|
        assert_raises(ActiveRecord::StatementInvalid) do
          Catalog::ProductAccess.transaction(requires_new: true) { venue.update_columns(seating_mode: mode) }
        end
      end
      parking = Catalog::ProductAccess.create!(event_product: @product, event_date: @date, type: "parking")
      assert_raises(ActiveRecord::StatementInvalid) do
        Catalog::ProductAccess.transaction(requires_new: true) { parking.update_columns(seating_mode: "general_admission") }
      end
    end

    test "venue access is valid with default usage limit" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "venue"
      )
      assert access.valid?, access.errors.full_messages.join(", ")
    end

    test "stream access requires required_access_protection" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "stream"
      )
      refute access.valid?
      assert_equal 1, access.errors[:required_access_protection].size
    end

    test "stream access is valid with signed protection" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "stream",
        required_access_protection: "signed"
      )
      assert access.valid?, access.errors.full_messages.join(", ")
    end

    test "venue access rejects required_access_protection" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "venue",
        required_access_protection: "signed"
      )
      refute access.valid?
      assert_equal 1, access.errors[:required_access_protection].size
    end

    test "parking access is valid" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "parking"
      )
      assert access.valid?, access.errors.full_messages.join(", ")
    end

    test "enforces unique product-date-type constraint" do
      Catalog::ProductAccess.create!(
        event_product: @product,
        event_date: @date,
        type: "venue"
      )
      duplicate = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "venue"
      )
      refute duplicate.valid?
    end

    test "usage limit above zero is valid" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "venue",
        usage_limit: 3
      )
      assert access.valid?, access.errors.full_messages.join(", ")
    end

    test "usage limit nil is valid (unlimited)" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "venue",
        usage_limit: nil
      )
      assert access.valid?, access.errors.full_messages.join(", ")
    end

    test "usage limit zero is invalid" do
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: @date,
        type: "venue",
        usage_limit: 0
      )
      refute access.valid?
    end

    test "event date must belong to same event" do
      other_event = events_events(:draft_concert)
      other_date = Events::EventDate.create!(
        event: other_event,
        starts_at: 1.day.from_now,
        ends_at: 1.day.from_now + 4.hours
      )
      access = Catalog::ProductAccess.new(
        event_product: @product,
        event_date: other_date,
        type: "venue"
      )
      refute access.valid?
    end

    test "STI is disabled on type column" do
      access = Catalog::ProductAccess.create!(
        event_product: @product,
        event_date: @date,
        type: "venue"
      )
      access.reload
      assert_equal "venue", access.type
      assert_equal "Catalog::ProductAccess", access.class.name
    end
  end
end
