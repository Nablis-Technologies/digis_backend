# frozen_string_literal: true

require "test_helper"

module Ticketing
  module AdmissionSlotSeatAssignments
    class AssignTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers

      test "group_ticket_assigns_one_seat_per_admission_slot" do
        setup_seat_checkout(admissions_per_unit: 3, quantity: 1, seat_count: 3)
        ticket = issue_seated_ticket

        result = Assign.call(ticket:, order_item: @seat_order_item, unit_number: 1)

        assert_predicate result, :success?, result.error&.message
        assignments = Ticketing::AdmissionSlotSeatAssignment.where(admission_slot: ticket.admission_slots)
          .order(:admission_slot_id)
        assert_equal 3, assignments.count
        assert_equal ticket.admission_slots.order(:position).pluck(:id).sort,
          assignments.pluck(:admission_slot_id).sort
        assert_equal [ @seat_date.id ], assignments.pluck(:event_date_id).uniq

        replay = Assign.call(ticket:, order_item: @seat_order_item, unit_number: 1)
        assert_predicate replay, :success?, replay.error&.message
        assert_equal 3, Ticketing::AdmissionSlotSeatAssignment.where(admission_slot: ticket.admission_slots).count
      end

      test "multi_date_package_assigns_distinct_seats_per_date" do
        setup_seat_checkout(admissions_per_unit: 2, quantity: 1, seat_count: 2, event_date_count: 2)
        ticket = issue_seated_ticket

        result = Assign.call(ticket:, order_item: @seat_order_item, unit_number: 1)

        assert_predicate result, :success?, result.error&.message
        assignments = Ticketing::AdmissionSlotSeatAssignment.where(admission_slot: ticket.admission_slots)
        assert_equal 4, assignments.count
        assert_equal @seat_dates.map(&:id).sort, assignments.pluck(:event_date_id).uniq.sort
        assert_equal [ 2 ], assignments.group(:event_date_id).count.values.uniq
        assert_equal [ 1 ], assignments.group(:event_seat_id).count.values.uniq
      end

      test "duplicate_active_slot_seat_assignment_is_rejected" do
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 3)
        ticket = issue_seated_ticket
        slot = ticket.admission_slots.sole
        other_order = create_seat_order(quantity: 1, admissions_per_unit: 1, buyer: core_users(:support))
        other_item = other_order.order_items.sole
        other_seat = @seat_map.event_seats.order(:seat_key).last
        other_reservation = Catalog::EventSeatReservation.create!(
          reservation_group_id: other_item.id,
          order_item: other_item,
          event_date: @seat_date,
          event_seat: other_seat,
          product_access: @seat_access,
          package_unit_number: 1,
          admission_position: 1,
          status: "committed",
          expires_at: other_order.expires_at,
          committed_at: Time.current,
          request_fingerprint: "b" * 64
        )
        duplicate = Ticketing::AdmissionSlotSeatAssignment.new(
          admission_slot: slot,
          event_date: @seat_date,
          event_seat: other_seat,
          event_seat_reservation: other_reservation,
          status: "assigned",
          assigned_at: Time.current
        )

        assert_raises(ActiveRecord::RecordNotUnique) do
          Ticketing::AdmissionSlotSeatAssignment.transaction(requires_new: true) do
            duplicate.save!(validate: false)
          end
        end
      end
    end

    class GeneralAdmissionAssignTest < ActiveSupport::TestCase
      include Ticketing::PackageWorkflowTestHelpers

      setup { setup_package_workflow(admissions_per_unit: 2) }

      test "ga_slots_remain_unassigned" do
        result = Assign.call(ticket: @ticket, order_item: @ticket.order_item, unit_number: @ticket.unit_number)

        assert_predicate result, :success?, result.error&.message
        assert_empty result.value
        assert_empty Ticketing::AdmissionSlotSeatAssignment.where(admission_slot: @ticket.admission_slots)
      end
    end
  end
end
