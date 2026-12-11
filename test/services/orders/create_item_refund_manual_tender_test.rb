# frozen_string_literal: true

require "test_helper"

module Orders
  class CreateItemRefundManualTenderTest < ActiveSupport::TestCase
    setup do
      @event = events_events(:ready_listing)
      @buyer = core_users(:attendee)
      @cashier = core_users(:super_admin)
      product = Catalog::EventProduct.create!(
        event: @event,
        name: "Cash adjustment refund #{SecureRandom.hex(4)}",
        type: "merchandise",
        status: "active",
        inventory_mode: "unlimited"
      )
      @order = Orders::Order.create!(
        event: @event, buyer_user: @buyer, sales_channel: "walk_up", status: "draft",
        charge_currency: "ETB", commercial_signature: "a" * 64,
        subtotal_minor: 1_000, discount_minor: 100, subsidy_minor: 0, fee_minor: 0, tax_minor: 0,
        adjustment_minor: 0, total_minor: 900, settlement_currency: "ETB",
        settlement_total_minor: 900, exchange_rate: 1, exchange_rate_source: "same_currency",
        exchange_rate_expires_at: 10.minutes.from_now, expires_at: 10.minutes.from_now,
        idempotency_key_digest: SecureRandom.hex(32), creation_request_digest: SecureRandom.hex(32)
      )
      @item = @order.order_items.create!(
        event_product: product, name_snapshot: product.name, type_snapshot: "merchandise", quantity: 1,
        base_currency: "ETB", base_unit_amount_minor: 1_000, charge_currency: "ETB",
        charge_unit_amount_minor: 1_000, exchange_rate: 1, discount_minor: 100,
        total_minor: 900, fulfillment_status: "fulfilled"
      )
      @adjustment = @order.order_adjustments.create!(
        order_item: @item, type: "discount", label: "Refundable counter discount",
        charged_to: "buyer", amount_minor: -100, currency: "ETB", refund_policy: "refundable",
        calculation_type: "fixed", fixed_amount_minor: 100
      )
      @order.update!(status: "pending_payment")
      @manual_tender = Orders::ManualTender.create!(
        order: @order, accepted_by: @cashier, status: "accepted", tendered_minor: 1_000,
        amount_due_minor: 900, received_minor: 900, change_minor: 100, currency: "ETB",
        idempotency_key_digest: SecureRandom.hex(32), request_digest: SecureRandom.hex(32),
        accepted_at: Time.current
      )
      @order.update_columns(status: "fulfilled", paid_at: Time.current)
    end

    test "cash item refund allocates its refundable order adjustment" do
      result = CreateItemRefund.call(
        manual_tender: @manual_tender,
        order_item: @item,
        quantity: 1,
        reason_code: "event_cancellation",
        idempotency_key: "manual-cash-adjustment-refund-#{SecureRandom.hex(4)}"
      )

      assert_predicate result, :success?, result.error&.message
      refund = result.value
      assert_equal "manual_review", refund.status
      assert_equal 900, refund.amount_minor
      assert_equal [ [ @adjustment.id, -100 ] ], refund.refund_items.sole
        .refund_adjustment_allocations.pluck(:order_adjustment_id, :amount_minor)
    end
  end
end
