# frozen_string_literal: true

require "test_helper"

module Catalog
  module Inventory
    class SeatReservationLifecycleTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      setup do
        setup_seat_checkout
        capacity = Catalog::Inventory::Reserve.call(
          product: @seat_product,
          event_date_ids: [ @seat_date.id ],
          venue_event_date_ids: [ @seat_date.id ],
          package_quantity: @seat_order_item.quantity,
          admissions_per_unit: @seat_order_item.admissions_per_unit_snapshot,
          owner: @seat_order_item,
          reservation_group_id: @seat_order_item.id,
          expires_at: @seat_expires_at
        )
        assert capacity.success?, capacity.error&.message
        seats = reserve_seat_holds
        assert seats.success?, seats.error&.message
      end

      test "generic inventory commit commits seat rows with capacity rows" do
        result = Commit.call(reservation_group_id: @seat_order_item.id)

        assert result.success?, result.error&.message
        assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).where(status: "committed").count
        venue = Catalog::VenueCapacityReservation.by_group(@seat_order_item.id).sole
        assert_equal "committed", venue.status
        assert_equal 0, @seat_date.reload.held_venue_count
        assert_equal 2, @seat_date.issued_venue_count
      end

      test "generic inventory release releases seats with capacity rows" do
        result = Release.call(reservation_group_id: @seat_order_item.id)

        assert result.success?, result.error&.message
        assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).where(status: "released").count
        assert_equal "released", Catalog::VenueCapacityReservation.by_group(@seat_order_item.id).sole.status
        assert_equal 0, @seat_date.reload.held_venue_count
        assert_equal 0, @seat_date.issued_venue_count
      end

      test "generic inventory expiry expires seats with capacity rows" do
        travel_to(@seat_expires_at + 1.second) do
          result = Expire.call

          assert result.success?, result.error&.message
          assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).where(status: "expired").count
          assert_equal "expired", Catalog::VenueCapacityReservation.by_group(@seat_order_item.id).sole.status
          assert_equal 0, @seat_date.reload.held_venue_count
        end
      end

      test "generic inventory expiry preserves held seats during payment settlement grace" do
        grace_deadline = @seat_expires_at + 5.minutes
        @seat_order.update!(status: "pending_payment")
        Orders::Payment.create!(
          order: @seat_order,
          attempt_number: 1,
          provider: "chapa",
          payment_method: "telebirr",
          status: "processing",
          amount_minor: @seat_order.total_minor,
          currency: @seat_order.charge_currency,
          commercial_signature: @seat_order.commercial_signature,
          buyer_fee_minor: 0,
          organizer_fee_minor: 0,
          provider_reference: "seat-expiry-grace-#{SecureRandom.hex(4)}",
          provider_merchant_reference: "sx#{SecureRandom.hex(4)}",
          idempotency_key: "seat-expiry-grace-#{SecureRandom.hex(4)}",
          settlement_grace_minutes: 5,
          settlement_grace_expires_at: grace_deadline
        )
        held_venue_count = @seat_date.reload.held_venue_count

        result = Expire.call(now: @seat_expires_at + 1.second)

        assert result.success?, result.error&.message
        assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).where(status: "held").count
        assert_equal held_venue_count, @seat_date.reload.held_venue_count
        assert_equal 2, Catalog::VenueCapacityReservation.by_group(@seat_order_item.id).sole.quantity_people
      end
    end
  end
end
