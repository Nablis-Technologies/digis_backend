# frozen_string_literal: true

require "test_helper"

module Catalog
  module Inventory
    class CommitSeatsTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      setup do
        setup_seat_checkout
        result = reserve_seat_holds
        assert result.success?, result.error&.message
      end

      test "commits held seat reservations idempotently" do
        result = CommitSeats.call(reservation_group_id: @seat_order_item.id)
        replay = CommitSeats.call(reservation_group_id: @seat_order_item.id)

        assert result.success?, result.error&.message
        assert replay.success?, replay.error&.message
        assert_equal %w[committed committed], result.value.map(&:status)
        assert result.value.all? { |reservation| reservation.committed_at.present? }
        assert_equal 2, Catalog::EventSeatReservation.by_group(@seat_order_item.id).count
      end
    end
  end
end
