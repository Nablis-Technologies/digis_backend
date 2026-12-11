# frozen_string_literal: true

require "test_helper"

module Catalog
  module Inventory
    class ExtendSeatsTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      setup do
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 1)
        held = reserve_seat_holds
        raise held.error.message if held.failure?
      end

      test "extends every held seat in a checkout group to settlement grace" do
        deadline = @seat_expires_at + 5.minutes

        result = ExtendSeats.call(
          reservation_group_ids: [ @seat_order_item.id ],
          expires_at: deadline,
          at: Time.current
        )

        assert_predicate result, :success?, result.error&.message
        assert_equal [ deadline.to_time.floor(6).utc ], result.value.map(&:expires_at).uniq

        replay = ExtendSeats.call(
          reservation_group_ids: [ @seat_order_item.id ],
          expires_at: deadline,
          at: Time.current
        )
        assert_predicate replay, :success?, replay.error&.message
        assert_equal 1, Catalog::EventSeatReservation.where(order_item: @seat_order_item, status: "held").count
      end

      test "does not extend committed seats" do
        committed = CommitSeats.call(reservation_group_id: @seat_order_item.id)
        assert_predicate committed, :success?, committed.error&.message

        result = ExtendSeats.call(
          reservation_group_ids: [ @seat_order_item.id ],
          expires_at: 5.minutes.from_now,
          at: Time.current
        )

        assert_predicate result, :failure?
        assert_equal "seat_reservation_extension_invalid", result.error.code
        assert_equal "committed", Catalog::EventSeatReservation.where(order_item: @seat_order_item).sole.status
      end
    end
  end
end
