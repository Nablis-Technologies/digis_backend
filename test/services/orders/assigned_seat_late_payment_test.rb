# frozen_string_literal: true

require "test_helper"

module Orders
  class AssignedSeatLatePaymentTest < ActiveSupport::TestCase
    include Catalog::SeatReservationTestHelpers

    setup do
      @creation_time = Time.current
      travel_to(@creation_time - 20.minutes) do
        create_messaging_policy
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 1, buyer: core_users(:support))
        reserve_seat_holds
        @seat_order.update!(status: "pending_payment")
        @payment = create_payment(grace_minutes: 15)
      end
      adapter = Payments::Providers::FakePaymentProvider.new(outcomes: {
        verify: [ Payments::Providers::Result.failure(failure_code: "declined") ]
      })
      Payments::Providers::Registry.register("chapa", adapter)
    end

    teardown do
      Payments::Providers::Registry.instance_variable_set(:@adapters, {})
    end

    test "a verified payment inside settlement grace commits the extended seat hold" do
      travel_to(@payment.settlement_grace_expires_at - 1.second) do
        grace_started = Orders::ExpireCheckout.call(now: @seat_order.expires_at + 1.second)
        assert_predicate grace_started, :success?, grace_started.error&.message
        seat_reservation = Catalog::EventSeatReservation.find_by!(order_item: @seat_order_item)
        assert_equal @payment.settlement_grace_expires_at, seat_reservation.expires_at

        accepted = Orders::AcceptPayment.call(payment: @payment.reload, at: Time.current)

        assert_predicate accepted, :success?, accepted.error&.message
        assert_equal "fulfilled", @seat_order.reload.status
        assert_equal "committed", Catalog::EventSeatReservation.find_by!(order_item: @seat_order_item).status
        assert_empty Orders::Refund.where(payment: @payment)
      end
    end

    test "late verified success after seat resale is reversed without issuing or stealing the seat" do
      grace_started = Orders::ExpireCheckout.call(now: @seat_order.expires_at + 1.second)
      assert_predicate grace_started, :success?, grace_started.error&.message
      assert_equal "pending_payment", @seat_order.reload.status
      assert_equal "held", Catalog::EventSeatReservation.find_by!(order_item: @seat_order_item).status
      assert_equal @payment.settlement_grace_expires_at,
        Catalog::EventSeatReservation.find_by!(order_item: @seat_order_item).expires_at

      expired = Orders::ExpireCheckout.call(now: @payment.settlement_grace_expires_at + 1.second)
      assert_predicate expired, :success?, expired.error&.message
      assert_equal "expired", @seat_order.reload.status
      assert_equal "failed", @payment.reload.status
      assert_equal "released", Catalog::EventSeatReservation.find_by!(order_item: @seat_order_item).status

      second_order = create_seat_order(quantity: 1, admissions_per_unit: 1, buyer: core_users(:core_admin))
      second_item = second_order.order_items.sole
      seat = @seat_map.event_seats.sole
      reserved = Catalog::Inventory::ReserveSeats.call(
        reservation_group_id: second_item.id,
        order_item: second_item,
        event_date_id: @seat_date.id,
        seat_assignments: [ {
          event_date_id: @seat_date.id,
          package_unit_number: 1,
          admission_position: 1,
          seat_id: seat.id
        } ],
        expires_at: second_order.expires_at
      )
      assert_predicate reserved, :success?, reserved.error&.message
      committed = Catalog::Inventory::CommitSeats.call(reservation_group_id: second_item.id)
      assert_predicate committed, :success?, committed.error&.message
      second_order.update!(status: "fulfilled", paid_at: Time.current)
      second_item.update!(fulfillment_status: "fulfilled")
      second_ticket = Ticketing::Packages::Issue.call(order_item: second_item, unit_number: 1)

      assert_predicate second_ticket, :success?, second_ticket.error&.message
      assert_equal 0, Ticketing::Ticket.where(order_item_id: @seat_order_item.id).count
      assert_equal 1, Ticketing::Ticket.where(order_item_id: second_item.id).count
      assert_equal "committed", Catalog::EventSeatReservation.find_by!(order_item: second_item).status
      assert_equal second_ticket.value.id, Ticketing::AdmissionSlotSeatAssignment.sole.admission_slot.ticket_id

      payload = {
        "status" => "paid",
        "provider_reference" => @payment.provider_reference,
        "merchant_reference" => @payment.provider_merchant_reference
      }
      received = Orders::RecordPaymentEvent.call(
        provider: "chapa",
        provider_event_id: "late-seat-paid-#{SecureRandom.hex(5)}",
        event_type: "payment.succeeded",
        payload:,
        raw_payload: JSON.generate(payload),
        signature: "test-signature",
        headers: { "X-Provider-Signature" => "test-signature" }
      )
      assert_predicate received, :success?, received.error&.message
      processed = Orders::ProcessPaymentEvent.call(event: received.value)

      assert_predicate processed, :success?, processed.error&.message
      assert_equal "late_payment", Orders::Refund.find_by!(payment: @payment).reason_code
      assert_equal "expired", @seat_order.reload.status
      assert_nil @payment.reload.accepted_at
      assert_equal "committed", Catalog::EventSeatReservation.find_by!(order_item: second_item).status
    end

    private

    def create_payment(grace_minutes:)
      Orders::Payment.create!(
        order: @seat_order,
        attempt_number: 1,
        provider: "chapa",
        payment_method: "telebirr",
        status: "processing",
        amount_minor: @seat_order.total_minor,
        currency: "ETB",
        commercial_signature: @seat_order.commercial_signature,
        buyer_fee_minor: 0,
        organizer_fee_minor: 0,
        provider_reference: "seat-late-ref-#{SecureRandom.hex(4)}",
        provider_merchant_reference: "late-#{SecureRandom.hex(6)}",
        idempotency_key: "seat-late-payment-#{SecureRandom.hex(4)}",
        settlement_grace_minutes: grace_minutes,
        settlement_grace_expires_at: @seat_order.expires_at + grace_minutes.minutes
      )
    end
  end
end
