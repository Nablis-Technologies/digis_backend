# frozen_string_literal: true

require "test_helper"

module Ticketing
  class AssignedSeatWalletTest < ActionDispatch::IntegrationTest
    include Core::AuthTestHelpers
    include Catalog::SeatReservationTestHelpers

    test "ticket wallet projects each slot's assigned seat and event date" do
      setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 1)
      ticket = issue_seated_ticket

      get "/tickets", headers: user_headers, as: :json

      assert_response :success
      wallet_ticket = response.parsed_body.fetch("data").find { |item| item.fetch("id") == ticket.id }
      assert_not_nil wallet_ticket
      slot = wallet_ticket.fetch("admission_slots").sole
      seat = slot.fetch("seat_assignments").sole
      assert_equal @seat_date.id, seat.fetch("event_date_id")
      assert_equal "main", seat.fetch("section_key")
      assert_equal "A", seat.fetch("row")
      assert_equal "1", seat.fetch("seat_label")
      refute seat.key?("buyer_user_id")
      refute seat.key?("qr_token")
    end
  end
end
