# frozen_string_literal: true

require "test_helper"

module Catalog
  module Public
    class SeatMapQueryTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @event.update_columns(status: "published", visibility: "public")
        @date = @event.event_dates.create!(
          starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        @revision = create_revision(seats: [ seat("main-1", "main", "1"), seat("vip-1", "vip", "1") ])
        Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision: @revision)
        @assigned = create_ticket_product("Assigned", seating_mode: "assigned_seating", section_keys: [ "main" ])
        @ga = create_ticket_product("General", seating_mode: "general_admission", section_keys: [])
      end

      test "unconfigured_date_has_no_public_map" do
        date = @event.event_dates.create!(
          starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        product = create_ticket_product("Unconfigured", seating_mode: "general_admission", section_keys: [], date:)

        result = SeatMapQuery.call(
          event_date: date, event_product: product, section_key: nil, cursor: nil, limit: 100, at: Time.current
        )

        assert result.failure?
        assert_equal "seat_map_unavailable", result.error.code
      end

      test "ga_offer_returns_no_seat_inventory" do
        result = query(product: @ga, section_key: nil)

        assert result.failure?
        assert_equal "seat_map_unavailable", result.error.code
      end

      test "section_read_is_product_scoped" do
        result = query(product: @assigned, section_key: "vip")

        assert result.failure?
        assert_equal "seat_section_unavailable", result.error.code
      end

      test "seat_page_is_bounded" do
        seats = 502.times.map { |index| seat("main-#{index.to_s.rjust(3, '0')}", "main", index.to_s) }
        revision = create_revision(seats:)
        Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision:)

        first = query(product: @assigned, section_key: "main", limit: 1_000)
        assert first.success?, first.error&.message
        assert_equal 500, first.value.seats.length
        assert first.value.next_cursor

        second = Prosopite.pause do
          query(product: @assigned, section_key: "main", cursor: first.value.next_cursor, limit: 500)
        end
        assert second.success?, second.error&.message
        assert_equal 2, second.value.seats.length
        assert_empty first.value.seats.map(&:id) & second.value.seats.map(&:id)
      end

      test "public_map_never_exposes_buyer_or_qr_data" do
        result = query(product: @assigned, section_key: "main", limit: 10)

        assert result.success?, result.error&.message
        attributes = result.value.seats.first.to_h.keys.map(&:to_s)
        refute_includes attributes, "phone"
        refute_includes attributes, "email"
        refute_includes attributes, "qr_payload"
        refute_includes attributes, "ticket_id"
      end

      test "an active seat hold is unavailable in both section summaries and pages" do
        order, order_item = create_order_item
        map = Events::EventDateSeatMap.active.find_by!(event_date_id: @date.id)
        seat = Events::EventSeat.find_by!(event_date_seat_map_id: map.id, seat_key: "main-1")
        access = Catalog::ProductAccess.find_by!(event_product_id: @assigned.id, event_date_id: @date.id)
        Catalog::EventSeatReservation.insert_all!([ {
          reservation_group_id: order_item.id,
          order_item_id: order_item.id,
          event_date_id: @date.id,
          event_seat_id: seat.id,
          product_access_id: access.id,
          package_unit_number: 1,
          admission_position: 1,
          status: "held",
          expires_at: order.expires_at,
          request_fingerprint: "b" * 64,
          created_at: Time.current,
          updated_at: Time.current
        } ])

        summary = query(product: @assigned, section_key: nil)
        page = query(product: @assigned, section_key: "main", limit: 10)

        assert_equal 0, summary.value.sections.sole.available_count
        assert_equal 1, summary.value.sections.sole.unavailable_count
        assert_equal "unavailable", page.value.seats.sole.status
      end

      private

      def query(product:, section_key:, cursor: nil, limit: 100)
        SeatMapQuery.call(
          event_date: @date, event_product: product, section_key:, cursor:, limit:, at: Time.current
        )
      end

      def create_ticket_product(name, seating_mode:, section_keys:, date: @date)
        product = Catalog::Products::CreateDraft.call(
          event: @event, actor: core_users(:super_admin),
          product_attributes: { name: "#{name} #{SecureRandom.hex(3)}", type: "ticket",
                                sales_start_at: 1.hour.ago, sales_end_at: 1.day.from_now },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          price_attributes: { type: "base", currency: "ETB", amount_minor: 500, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        ).value
        access = product.product_accesses.create!(event_date: date, type: "venue", seating_mode:)
        section_keys.each { |key| Catalog::SeatSectionProduct.create!(product_access: access, section_key: key) }
        activated = Catalog::Products::Activate.call(product:, actor: core_users(:super_admin))
        assert activated.success?, activated.error&.message
        product.reload
      end

      def create_revision(seats:)
        sections = seats.map { |entry| entry["section_key"] }.uniq.map { |key| { "key" => key, "label" => key.titleize } }
        Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall),
          version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
          status: "published", published_at: Time.current,
          geometry: { "shapes" => [], "sections" => sections, "seats" => seats }
        )
      end

      def create_order_item
        order = Orders::Order.create!(
          event: @event, buyer_user: core_users(:attendee), sales_channel: "online", status: "draft",
          charge_currency: "ETB", commercial_signature: "a" * 64,
          subtotal_minor: 500, discount_minor: 0, subsidy_minor: 0, fee_minor: 0, tax_minor: 0,
          adjustment_minor: 0, total_minor: 500, settlement_currency: "ETB", settlement_total_minor: 500,
          exchange_rate: 1, exchange_rate_source: "same_currency", expires_at: 10.minutes.from_now,
          idempotency_key_digest: SecureRandom.hex(32), creation_request_digest: SecureRandom.hex(32)
        )
        item = order.order_items.create!(
          event_product: @assigned, name_snapshot: @assigned.name, type_snapshot: "ticket", quantity: 1,
          admissions_per_unit_snapshot: 1, base_currency: "ETB", base_unit_amount_minor: 500,
          charge_currency: "ETB", charge_unit_amount_minor: 500, exchange_rate: 1,
          discount_minor: 0, total_minor: 500, fulfillment_status: "pending"
        )
        [ order, item ]
      end

      def seat(key, section_key, label)
        { "key" => key, "section_key" => section_key, "row" => "A", "label" => label,
          "x" => 100, "y" => 100 }
      end
    end
  end
end
