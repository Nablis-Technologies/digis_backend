# frozen_string_literal: true

require "test_helper"

module Events
  module Cancellation
    class ProcessPaymentGiftTest < ActiveSupport::TestCase
      include Events::CancellationTestHelpers
      include Orders::GiftPurchaseTestHelpers

      setup do
        @event = events_events(:ready_listing)
        @actor = core_users(:core_admin)
        setup_gift_purchase_context
      end

      test "event cancellation refunds an unclaimed gift to the original payer without requiring a ticket row" do
        payment = create_gift_payment
        cancellation = initiate_cancellation
        prepared = PrepareBatch.call(cancellation:)
        assert_predicate prepared, :success?, prepared.error&.message
        assert_equal "revoked", @gift_purchase.reload.status

        result = nil
        Orders::SubmitRefund.expects(:call).returns(Core::BaseService::Result.success(nil))
        result = ProcessPayment.call(cancellation:)

        assert_predicate result, :success?, result.error&.message
        refund = Orders::Refund.joins(:refund_items).find_by!(refund_items: { order_item_id: @gift_order_item.id })
        assert_equal payment.id, refund.payment_id
        assert_equal @gift_order.buyer_user_id, refund.payment.order.buyer_user_id
        assert_equal cancellation.id, refund.event_cancellation_id
        assert_nil refund.refund_items.sole.ticket_id
        assert_equal "created", refund.status
      end

      private

      def create_gift_payment
        Orders::Payment.create!(
          order: @gift_order,
          attempt_number: 1,
          provider: "chapa",
          payment_method: "telebirr",
          status: "succeeded",
          amount_minor: @gift_order.total_minor,
          currency: @gift_order.charge_currency,
          commercial_signature: @gift_order.commercial_signature,
          buyer_fee_minor: 0,
          organizer_fee_minor: 0,
          idempotency_key: "cancellation-gift-payment-#{SecureRandom.hex(5)}",
          provider_reference: "cancellation-gift-provider-#{SecureRandom.hex(4)}",
          accepted_at: Time.current,
          succeeded_at: Time.current,
          settlement_grace_minutes: 5,
          settlement_grace_expires_at: @gift_order.expires_at + 5.minutes
        )
      end
    end
  end

  class ProcessPaymentUnissuedTicketTest < ActiveSupport::TestCase
    include Commercial::GovernanceTestHelpers
    include Events::CancellationTestHelpers
    include BoxOffice::SalesTestHelpers

    setup do
      @event = events_events(:ready_listing)
      setup_box_office_sale_context
      @buyer = core_users(:attendee)
      @actor = core_users(:super_admin)
    end

    test "event cancellation refunds an accepted ticket line before the issuance outbox creates a ticket" do
      selection = Orders::AdmissionSelections::Create.call(
        event: @event,
        buyer: @buyer,
        idempotency_key: "unissued-cancellation-order-#{SecureRandom.hex(4)}",
        selection: { items: @items, charge_currency: "ETB" }
      )
      assert_predicate selection, :success?, selection.error&.message
      order = selection.value.order
      item = order.order_items.sole
      order.update_columns(status: "fulfilled", paid_at: Time.current)
      item.update_columns(fulfillment_status: "fulfilled")
      payment = Orders::Payment.create!(
        order:, attempt_number: 1, provider: "chapa", payment_method: "telebirr",
        status: "succeeded", amount_minor: order.total_minor, currency: order.charge_currency,
        commercial_signature: order.commercial_signature, buyer_fee_minor: 0, organizer_fee_minor: 0,
        idempotency_key: "unissued-cancellation-payment-#{SecureRandom.hex(4)}",
        provider_reference: "unissued-provider-#{SecureRandom.hex(4)}",
        accepted_at: Time.current, succeeded_at: Time.current,
        settlement_grace_minutes: 5,
        settlement_grace_expires_at: order.expires_at + 5.minutes
      )
      assert_empty Ticketing::Ticket.where(order_item: item)
      cancellation = initiate_cancellation
      prepared = Events::Cancellation::PrepareBatch.call(cancellation:)
      assert_predicate prepared, :success?, prepared.error&.message
      Orders::SubmitRefund.expects(:call).returns(Core::BaseService::Result.success(nil))

      result = Events::Cancellation::ProcessPayment.call(cancellation:)

      assert_predicate result, :success?, result.error&.message
      refund = Orders::Refund.find_by(payment:, event_cancellation: cancellation)
      assert_not_nil refund, "an accepted no-ticket order item must still create a refund obligation"
      assert_equal "created", refund.status
      assert_equal item.id, refund.refund_items.sole.order_item_id
      assert_nil refund.refund_items.sole.ticket_id
    end
  end
end
