# frozen_string_literal: true

require "test_helper"

module Ticketing
  module AdmissionSlotSeatAssignments
    class ReleaseTest < ActiveSupport::TestCase
      include Catalog::SeatReservationTestHelpers
      include Events::CancellationTestHelpers

      setup do
        create_messaging_policy
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 2, event_date_count: 2)
        @ticket = issue_seated_ticket
        assigned = Assign.call(ticket: @ticket, order_item: @seat_order_item, unit_number: 1)
        raise assigned.error.message if assigned.failure?
        @payment = create_payment_for(@seat_order)
      end

      test "keeps seats assigned while refund is processing or under manual review" do
        refund_item = create_date_refund(status: "processing")

        processing = Release.call(refund_item:)
        refund_item.refund.update!(status: "manual_review")
        manual_review = Release.call(refund_item:)

        assert_predicate processing, :failure?
        assert_equal "seat_assignment_not_releasable", processing.error.code
        assert_predicate manual_review, :failure?
        assert_equal "seat_assignment_not_releasable", manual_review.error.code
        assert_equal 2, Ticketing::AdmissionSlotSeatAssignment.where(
          admission_slot: @ticket.admission_slots, status: "assigned"
        ).count
        assert_equal 2, Catalog::EventSeatReservation.where(
          order_item: @seat_order_item, status: "committed"
        ).count
      end

      test "successful date refund releases only the affected date assignment" do
        refund_item = create_date_refund(status: "succeeded")
        applied = Ticketing::ApplyDateRefund.call(refund: refund_item.refund)
        assert_predicate applied, :success?, applied.error&.message

        result = Release.call(refund_item:, at: Time.current)

        assert_predicate result, :success?, result.error&.message
        assert_equal [ @seat_dates.first.id ], Ticketing::AdmissionSlotSeatAssignment.where(
          admission_slot: @ticket.admission_slots, status: "assigned"
        ).pluck(:event_date_id)
        assert_equal [ @seat_dates.last.id ], Ticketing::AdmissionSlotSeatAssignment.where(
          admission_slot: @ticket.admission_slots, status: "released"
        ).pluck(:event_date_id)
        assert_equal [ "committed", "released" ], Catalog::EventSeatReservation.where(
          order_item: @seat_order_item
        ).order(:event_date_id).pluck(:status)

        replay = Release.call(refund_item:, at: Time.current)
        assert_predicate replay, :success?, replay.error&.message
        assert_equal 1, Ticketing::AdmissionSlotSeatAssignment.where(
          release_refund_item: refund_item, status: "released"
        ).count

        issuance_replay = Ticketing::Packages::Issue.call(
          order_item: @seat_order_item, unit_number: 1
        )
        assert_predicate issuance_replay, :success?, issuance_replay.error&.message
        assert_equal 1, Ticketing::AdmissionSlotSeatAssignment.where(
          admission_slot: @ticket.admission_slots, status: "released"
        ).count
      end

      test "successful refund outbox transition releases the date seat after credential exclusion" do
        refund_item = create_date_refund(status: "succeeded")
        outbox_event = Core::Outbox::Publish.call(
          topic: "orders",
          event_type: "orders.refund.succeeded",
          aggregate: refund_item.refund,
          payload: {
            refund_id: refund_item.refund_id,
            payment_id: @payment.id,
            status: "succeeded",
            refund_type: "item_refund"
          },
          idempotency_key: "seat-refund-succeeded-#{refund_item.refund_id}"
        ).value

        dispatched = Core::Outbox::Dispatch.call(event_id: outbox_event.id)

        assert_predicate dispatched, :success?, dispatched.error&.message
        assert_equal [ @seat_dates.last.id ], @ticket.reload.current_credential_generation.excluded_event_date_ids.map(&:to_s)
        assert_equal 1, Ticketing::AdmissionSlotSeatAssignment.where(
          release_refund_item: refund_item, status: "released"
        ).count
        assert_equal "released", Catalog::EventSeatReservation.find_by!(
          event_date: @seat_dates.last, order_item: @seat_order_item
        ).status
      end

      test "successful package refund releases every assignment only after ticket revocation" do
        cancelled = Ticketing::CancelPaidPackage.call(
          ticket: @ticket,
          actor: core_users(:super_admin),
          idempotency_key: "seat-package-refund-#{SecureRandom.hex(4)}"
        )
        assert_predicate cancelled, :success?, cancelled.error&.message
        refund = cancelled.value
        refund.update!(status: "succeeded")
        outbox_event = Core::Outbox::Publish.call(
          topic: "orders",
          event_type: "orders.refund.succeeded",
          aggregate: refund,
          payload: {
            refund_id: refund.id,
            payment_id: @payment.id,
            status: "succeeded",
            refund_type: "item_refund"
          },
          idempotency_key: "seat-package-refund-succeeded-#{refund.id}"
        ).value

        dispatched = Core::Outbox::Dispatch.call(event_id: outbox_event.id)

        assert_predicate dispatched, :success?, dispatched.error&.message
        assert_equal "refunded", @ticket.reload.status
        assert_equal 2, Ticketing::AdmissionSlotSeatAssignment.where(
          admission_slot: @ticket.admission_slots, status: "released"
        ).count
        assert_equal 2, Catalog::EventSeatReservation.where(
          order_item: @seat_order_item, status: "released"
        ).count

        replay = Ticketing::Packages::Issue.call(order_item: @seat_order_item, unit_number: 1)
        assert_predicate replay, :success?, replay.error&.message
        assert_equal 2, Ticketing::AdmissionSlotSeatAssignment.where(
          admission_slot: @ticket.admission_slots, status: "released"
        ).count
      end

      test "successful event-cancellation refund releases committed seats before a ticket exists" do
        @event = @seat_event
        @actor = core_users(:super_admin)
        @seat_order = create_seat_order(quantity: 1, admissions_per_unit: 1)
        @seat_order_item = @seat_order.order_items.sole
        @seat_expires_at = @seat_order.expires_at
        seat_id = @seat_map.event_seats.order(:seat_key).last.id
        reserved = reserve_seat_holds(assignments: [ {
          event_date_id: @seat_date.id, package_unit_number: 1, admission_position: 1, seat_id:
        } ])
        assert_predicate reserved, :success?, reserved.error&.message
        committed = Catalog::Inventory::Commit.call(reservation_group_id: @seat_order_item.id)
        assert_predicate committed, :success?, committed.error&.message
        @seat_order.update!(status: "pending_payment", paid_at: nil)
        payment = create_payment_for(@seat_order)
        @seat_order.update!(status: "fulfilled", paid_at: Time.current)
        @seat_order_item.update!(fulfillment_status: "fulfilled")
        cancellation = initiate_cancellation
        refund_result = Orders::CreateItemRefund.call(
          payment:, order_item: @seat_order_item, quantity: 1,
          reason_code: "event_cancellation", idempotency_key: "unissued-seated-refund-#{SecureRandom.hex(4)}",
          event_cancellation: cancellation
        )
        assert_predicate refund_result, :success?, refund_result.error&.message
        refund = refund_result.value
        refund.update_columns(status: "succeeded", pending_reason: nil)
        refund_item = refund.refund_items.sole
        assert_nil refund_item.ticket_id
        assert_empty Ticketing::Ticket.where(order_item: @seat_order_item)

        result = Release.call(refund_item:)

        assert_predicate result, :success?, result.error&.message
        assert_equal 1, Catalog::EventSeatReservation.by_group(@seat_order_item.id)
          .where(status: "released").count
      end

      private

      def create_payment_for(order)
        Orders::Payment.create!(
          order:,
          attempt_number: 1,
          provider: "chapa",
          payment_method: "telebirr",
          status: "succeeded",
          amount_minor: order.total_minor,
          currency: order.charge_currency,
          commercial_signature: order.commercial_signature,
          buyer_fee_minor: 0,
          organizer_fee_minor: 0,
          idempotency_key: "seat-refund-payment-#{SecureRandom.hex(5)}",
          provider_reference: "seat-refund-provider-#{SecureRandom.hex(4)}",
          accepted_at: Time.current,
          succeeded_at: Time.current,
          settlement_grace_minutes: 5,
          settlement_grace_expires_at: order.expires_at + 5.minutes
        )
      end

      def create_date_refund(status:)
        refund = Orders::Refund.create!(
          payment: @payment,
          type: "item_refund",
          idempotency_key: "seat-date-refund-#{SecureRandom.hex(5)}",
          amount_minor: 500,
          currency: "ETB",
          status:,
          reason_code: "schedule_change"
        )
        Orders::RefundItem.create!(
          refund:,
          order_item: @seat_order_item,
          ticket: @ticket,
          event_date: @seat_dates.last,
          quantity: 1,
          subtotal_minor: 500,
          amount_minor: 500
        )
      end
    end
  end
end
