# frozen_string_literal: true

require "test_helper"

module Catalog
  module Inventory
    class ReleaseSeatsTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      setup do
        setup_seat_checkout
        result = reserve_seat_holds
        assert result.success?, result.error&.message
      end

      test "releases held seats idempotently" do
        result = ReleaseSeats.call(reservation_group_id: @seat_order_item.id)
        replay = ReleaseSeats.call(reservation_group_id: @seat_order_item.id)

        assert result.success?, result.error&.message
        assert replay.success?, replay.error&.message
        assert_equal %w[released released], result.value.map(&:status)
        assert result.value.all? { |reservation| reservation.released_at.present? }
        assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).count
      end

      test "expires a held seat group with the expiry lifecycle status" do
        travel_to(@seat_expires_at + 1.second) do
          result = Expire.call

          assert result.success?, result.error&.message
          assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).where(status: "expired").count
        end
      end
    end
  end
end
