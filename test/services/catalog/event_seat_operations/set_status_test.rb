# frozen_string_literal: true

require "test_helper"

module Catalog
  module EventSeatOperations
    class SetStatusTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      setup do
        setup_seat_checkout
        @seat = @seat_map.event_seats.order(:seat_key).first
        @actor = core_users(:super_admin)
      end

      test "blocks an available seat and records an idempotent audit transition" do
        key = SecureRandom.uuid
        operation = -> do
          SetStatus.call(seat: @seat, status: "blocked", actor: @actor, reason: "maintenance", idempotency_key: key)
        end

        assert_audit_idempotent(
          operation,
          action: "catalog.event_seat.status_changed",
          auditable_type: "Events::EventSeat",
          auditable_id: @seat.id
        )
        assert_equal "blocked", @seat.reload.status
      end

      test "does not block a seat while it has a live hold" do
        assert reserve_seat_holds.success?
        reservation = Catalog::EventSeatReservation.find_by!(event_seat: @seat)
        result = SetStatus.call(
          seat: @seat, status: "blocked", actor: @actor, reason: "maintenance",
          idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "seat_has_active_reservation", result.error.code
        assert_equal "held", reservation.reload.status
        assert_equal "available", @seat.reload.status
      end

      test "does not block a committed seat" do
        assert reserve_seat_holds.success?
        committed = Catalog::Inventory::CommitSeats.call(reservation_group_id: @seat_order_item.id)
        assert committed.success?, committed.error&.message

        result = SetStatus.call(
          seat: @seat, status: "blocked", actor: @actor, reason: "maintenance",
          idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "seat_has_active_reservation", result.error.code
        assert_equal "available", @seat.reload.status
      end

      test "requires an organizer reason and rejects unauthorized actors" do
        missing_reason = SetStatus.call(
          seat: @seat, status: "blocked", actor: @actor, reason: " ", idempotency_key: SecureRandom.uuid
        )
        unauthorized = SetStatus.call(
          seat: @seat, status: "blocked", actor: core_users(:attendee), reason: "maintenance",
          idempotency_key: SecureRandom.uuid
        )

        assert_equal "seat_status_reason_required", missing_reason.error.code
        assert_equal "unauthorized", unauthorized.error.code
        assert_equal "available", @seat.reload.status
      end
    end
  end
end
