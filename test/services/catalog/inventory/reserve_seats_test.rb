# frozen_string_literal: true

require "test_helper"

module Catalog
  module Inventory
    class ReserveSeatsTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @date = @event.event_dates.create!(
          starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        @revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall),
          version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
          status: "published", published_at: Time.current,
          geometry: {
            "shapes" => [],
            "sections" => [ { "key" => "main", "label" => "Main" } ],
            "seats" => [
              seat_geometry("seat-1", "1"),
              seat_geometry("seat-2", "2")
            ]
          }
        )
        @map = Events::EventDateSeatMap.replace_snapshot!(event_date: @date, revision: @revision)
        @product = create_assigned_ticket
        @access = @product.product_accesses.sole
        @order, @order_item = create_order_item
        @expires_at = @order.expires_at
      end

      test "holds all selected seats and freezes the date snapshot in one transaction" do
        result = reserve(assignments: [
          assignment("seat-1", package_unit_number: 1, admission_position: 1),
          assignment("seat-2", package_unit_number: 1, admission_position: 2)
        ])

        assert result.success?, result.error&.message
        assert_equal %w[held held], result.value.map(&:status)
        assert_equal [ 1, 2 ], result.value.map(&:admission_position).sort
        assert @map.reload.seat_inventory_frozen_at.present?
        assert_equal 2, Catalog::EventSeatReservation.where(order_item: @order_item).count
      end

      test "accepts expiry fractions that PostgreSQL truncates to the persisted microsecond" do
        persisted_expiry = @order.reload.expires_at
        result = reserve(
          assignments: [
            assignment("seat-1", package_unit_number: 1, admission_position: 1),
            assignment("seat-2", package_unit_number: 1, admission_position: 2)
          ],
          expires_at: persisted_expiry + Rational(793, 1_000_000_000)
        )

        assert result.success?, result.error&.message
        assert_equal persisted_expiry, result.value.first.expires_at
      end

      test "rejects a reservation expiry that differs at persisted timestamp precision" do
        persisted_expiry = @order.reload.expires_at
        result = reserve(
          assignments: [
            assignment("seat-1", package_unit_number: 1, admission_position: 1),
            assignment("seat-2", package_unit_number: 1, admission_position: 2)
          ],
          expires_at: persisted_expiry + Rational(1, 1_000_000)
        )

        assert result.failure?
        assert_equal "seat_reservation_invalid", result.error.code
        assert_empty Catalog::EventSeatReservation.where(order_item: @order_item)
      end

      test "rejects duplicate or foreign seats without creating a partial hold" do
        result = reserve(assignments: [
          assignment("seat-1", package_unit_number: 1, admission_position: 1),
          assignment(SecureRandom.uuid, package_unit_number: 1, admission_position: 2)
        ])

        assert result.failure?
        assert_equal "seat_unavailable", result.error.code
        assert_empty Catalog::EventSeatReservation.where(order_item: @order_item)
        assert_nil @map.reload.seat_inventory_frozen_at
      end

      test "rejects one physical seat selected for two admission slots" do
        seat_id = @map.event_seats.find_by!(seat_key: "seat-1").id
        result = reserve(assignments: [
          assignment(seat_id, package_unit_number: 1, admission_position: 1),
          assignment(seat_id, package_unit_number: 1, admission_position: 2)
        ])

        assert result.failure?
        assert_equal "seat_reservation_invalid", result.error.code
        assert_empty Catalog::EventSeatReservation.where(order_item: @order_item)
        assert_nil @map.reload.seat_inventory_frozen_at
      end

      test "same group replays identical holds and conflicts on changed seat selection" do
        seats = [
          assignment("seat-1", package_unit_number: 1, admission_position: 1),
          assignment("seat-2", package_unit_number: 1, admission_position: 2)
        ]
        first = reserve(assignments: seats)
        replay = reserve(assignments: seats)
        changed = reserve(assignments: [
          assignment("seat-2", package_unit_number: 1, admission_position: 1),
          assignment("seat-1", package_unit_number: 1, admission_position: 2)
        ])

        assert first.success?, first.error&.message
        assert replay.success?, replay.error&.message
        assert_equal first.value.map(&:id), replay.value.map(&:id)
        assert changed.failure?
        assert_equal "seat_reservation_conflict", changed.error.code
        assert_equal 2, Catalog::EventSeatReservation.where(order_item: @order_item).count
      end

      test "a blocked seat cannot be reserved" do
        Events::EventSeat.find_by!(event_date_seat_map: @map, seat_key: "seat-2").update!(status: "blocked")
        result = reserve(assignments: [
          assignment("seat-1", package_unit_number: 1, admission_position: 1),
          assignment("seat-2", package_unit_number: 1, admission_position: 2)
        ])

        assert result.failure?
        assert_equal "seat_unavailable", result.error.code
        assert_empty Catalog::EventSeatReservation.where(order_item: @order_item)
      end

      test "database rejects a second live reservation for one physical seat" do
        result = reserve(assignments: [
          assignment("seat-1", package_unit_number: 1, admission_position: 1),
          assignment("seat-2", package_unit_number: 1, admission_position: 2)
        ])
        assert result.success?, result.error&.message
        second_order, second_item = create_order_item(buyer: core_users(:support))
        seat = @map.event_seats.find_by!(seat_key: "seat-1")

        assert_raises(ActiveRecord::RecordNotUnique) do
          Catalog::EventSeatReservation.transaction(requires_new: true) do
            Catalog::EventSeatReservation.insert_all!([ {
              reservation_group_id: second_item.id,
              order_item_id: second_item.id,
              event_date_id: @date.id,
              event_seat_id: seat.id,
              product_access_id: @access.id,
              package_unit_number: 1,
              admission_position: 1,
              status: "held",
              expires_at: 10.minutes.from_now,
              request_fingerprint: "a" * 64,
              created_at: Time.current,
              updated_at: Time.current
            } ])
          end
        end
        assert_predicate second_order, :persisted?
      end

      test "database rejects direct status changes while a seat is reserved" do
        result = reserve(assignments: [
          assignment("seat-1", package_unit_number: 1, admission_position: 1),
          assignment("seat-2", package_unit_number: 1, admission_position: 2)
        ])
        assert result.success?, result.error&.message
        seat = @map.event_seats.find_by!(seat_key: "seat-1")

        assert_raises(ActiveRecord::StatementInvalid) do
          Events::EventSeat.transaction(requires_new: true) { seat.update_columns(status: "blocked") }
        end
        assert_equal "available", seat.reload.status
      end

      private

      def create_assigned_ticket
        product = Catalog::Products::CreateDraft.call(
          event: @event, actor: core_users(:super_admin),
          product_attributes: { name: "Seat hold #{SecureRandom.hex(3)}", type: "ticket",
                                sales_start_at: 1.hour.ago, sales_end_at: 1.day.from_now },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 2 },
          price_attributes: { type: "base", currency: "ETB", amount_minor: 1_000, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        ).value
        access = product.product_accesses.create!(event_date: @date, type: "venue", seating_mode: "assigned_seating")
        Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
        activated = Catalog::Products::Activate.call(product:, actor: core_users(:super_admin))
        raise activated.error.message if activated.failure?

        product.reload
      end

      def create_order_item(buyer: core_users(:attendee))
        amount = 1_000
        order = Orders::Order.create!(
          event: @event,
          buyer_user: buyer,
          sales_channel: "online",
          status: "draft",
          charge_currency: "ETB",
          commercial_signature: "a" * 64,
          subtotal_minor: amount,
          discount_minor: 0,
          subsidy_minor: 0,
          fee_minor: 0,
          tax_minor: 0,
          adjustment_minor: 0,
          total_minor: amount,
          settlement_currency: "ETB",
          settlement_total_minor: amount,
          exchange_rate: 1,
          exchange_rate_source: "same_currency",
          expires_at: 10.minutes.from_now,
          idempotency_key_digest: SecureRandom.hex(32),
          creation_request_digest: SecureRandom.hex(32)
        )
        item = order.order_items.create!(
          event_product: @product,
          name_snapshot: @product.name,
          type_snapshot: "ticket",
          quantity: 1,
          admissions_per_unit_snapshot: 2,
          base_currency: "ETB",
          base_unit_amount_minor: amount,
          charge_currency: "ETB",
          charge_unit_amount_minor: amount,
          exchange_rate: 1,
          discount_minor: 0,
          total_minor: amount,
          fulfillment_status: "pending"
        )
        [ order, item ]
      end

      def reserve(assignments:, expires_at: @expires_at)
        ReserveSeats.call(
          reservation_group_id: @order_item.id,
          order_item: @order_item,
          event_date_id: @date.id,
          seat_assignments: assignments,
          expires_at:
        )
      end

      def assignment(seat_key, package_unit_number:, admission_position:)
        seat = Events::EventSeat.find_by(event_date_seat_map: @map, seat_key:)
        Orders::AdmissionSelectionEnvelope::SeatAssignment.new(
          event_date_id: @date.id.to_s,
          package_unit_number:,
          admission_position:,
          seat_id: (seat&.id || seat_key).to_s
        )
      end

      def seat_geometry(key, label)
        { "key" => key, "section_key" => "main", "row" => "A", "label" => label, "x" => 100, "y" => 100 }
      end
    end
  end
end
