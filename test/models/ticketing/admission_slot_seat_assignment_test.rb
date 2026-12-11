# frozen_string_literal: true

require "test_helper"

module Ticketing
  class AdmissionSlotSeatAssignmentTest < ActiveSupport::TestCase
    include Catalog::SeatReservationTestHelpers

    setup do
      setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 2)
      @ticket = issue_seated_ticket
      @assignment = Ticketing::AdmissionSlotSeatAssignment.sole
      @other_seat = @seat_map.event_seats.where.not(id: @assignment.event_seat_id).sole
    end

    test "database rejects rewriting a durable seat identity" do
      assert_raises(ActiveRecord::StatementInvalid) do
        Ticketing::AdmissionSlotSeatAssignment.transaction(requires_new: true) do
          Ticketing::AdmissionSlotSeatAssignment.connection.execute(
            "UPDATE ticketing_admission_slot_seat_assignments " \
            "SET event_seat_id = '#{@other_seat.id}' WHERE id = '#{@assignment.id}'"
          )
        end
      end

      refute_equal @other_seat.id, @assignment.reload.event_seat_id
    end

    test "database prevents deleting assignment history" do
      assert_raises(ActiveRecord::StatementInvalid) do
        Ticketing::AdmissionSlotSeatAssignment.transaction(requires_new: true) do
          Ticketing::AdmissionSlotSeatAssignment.connection.execute(
            "DELETE FROM ticketing_admission_slot_seat_assignments WHERE id = '#{@assignment.id}'"
          )
        end
      end

      assert Ticketing::AdmissionSlotSeatAssignment.exists?(@assignment.id)
    end
  end
end
