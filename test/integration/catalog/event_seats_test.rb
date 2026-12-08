# frozen_string_literal: true

require "test_helper"

module Catalog
  class EventSeatsTest < ActionDispatch::IntegrationTest
    include Core::AuthTestHelpers
    include Catalog::SeatReservationTestHelpers

    setup do
      setup_seat_checkout
      @seat = @seat_map.event_seats.order(:seat_key).first
    end

    test "organizer can block and reopen an unreserved seat" do
      patch seat_path,
            params: { seat: { status: "blocked", reason: "maintenance" } },
            headers: admin_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :ok
      assert_equal "blocked", response.parsed_body.dig("data", "status")
      assert_equal "blocked", @seat.reload.status

      patch seat_path,
            params: { seat: { status: "available", reason: "repair complete" } },
            headers: admin_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :ok
      assert_equal "available", @seat.reload.status
    end

    test "cannot block a seat with an active hold" do
      held = reserve_seat_holds
      assert held.success?, held.error&.message

      patch seat_path,
            params: { seat: { status: "blocked", reason: "maintenance" } },
            headers: admin_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :conflict
      assert_equal "seat_has_active_reservation", response.parsed_body.fetch("code")
      assert_equal "available", @seat.reload.status
    end

    test "missing_idempotency_key_returns_400_for_seat_status_change" do
      patch seat_path, params: { seat: { status: "blocked", reason: "maintenance" } },
            headers: admin_headers, as: :json

      assert_response :bad_request
      assert_equal "missing_idempotency_key", response.parsed_body.fetch("code")
      assert_equal "available", @seat.reload.status
    end

    test "attendee cannot change seat status" do
      patch seat_path,
            params: { seat: { status: "blocked", reason: "maintenance" } },
            headers: user_headers.merge("Idempotency-Key" => SecureRandom.uuid),
            as: :json

      assert_response :forbidden
      assert_equal "available", @seat.reload.status
    end

    private

    def seat_path
      "/events/#{@seat_event.id}/event_dates/#{@seat_date.id}/seats/#{@seat.id}"
    end
  end
end
