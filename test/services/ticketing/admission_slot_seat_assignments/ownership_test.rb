# frozen_string_literal: true

require "test_helper"

module Ticketing
  module AdmissionSlotSeatAssignments
    class OwnershipTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      test "ticket transfer retains the seat assignment on the same admission slot" do
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 1)
        @seat_product.ticket_type.update!(transferable: true)
        ticket = issue_seated_ticket
        assignment = Ticketing::AdmissionSlotSeatAssignment.sole
        recipient = core_users(:core_admin)
        initiated = Ticketing::Transfers::Initiate.call(
          ticket:,
          actor: core_users(:attendee),
          phone: recipient.phone,
          idempotency_key: "assigned-seat-transfer-#{SecureRandom.hex(5)}"
        )
        assert_predicate initiated, :success?, initiated.error&.message

        accepted = Ticketing::Transfers::Accept.call(token: initiated.value.token, actor: recipient)

        assert_predicate accepted, :success?, accepted.error&.message
        assert_equal recipient.id, ticket.reload.owner_user_id
        assert_equal assignment.id, Ticketing::AdmissionSlotSeatAssignment.sole.id
        assert_equal ticket.id, assignment.admission_slot.reload.ticket_id
        assert_equal "assigned", assignment.reload.status
        assert_equal "committed", assignment.event_seat_reservation.reload.status
      end
    end
  end
end
