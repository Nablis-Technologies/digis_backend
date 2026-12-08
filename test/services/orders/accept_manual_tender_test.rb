# frozen_string_literal: true

require "test_helper"

module Orders
  class AcceptManualTenderTest < ActiveSupport::TestCase
    include Commercial::GovernanceTestHelpers
    include BoxOffice::SalesTestHelpers

    setup do
      assert defined?(Orders::AcceptManualTender), "manual tender acceptance is not implemented yet"
      setup_box_office_sale_context
    end

    test "manual_tender_records_actor_and_receipt" do
      order = create_walk_up_order

      result = AcceptManualTender.call(
        order:,
        actor: @actor,
        tendered_minor: 1_250,
        receipt_reference: "COUNTER-1234",
        idempotency_key: "manual-tender-actor-receipt"
      )

      assert_predicate result, :success?, result.error&.message
      tender = result.value
      assert_equal order.id, tender.order_id
      assert_equal @actor.id, tender.accepted_by_id
      assert_equal "ETB", tender.currency
      assert_equal 1_000, tender.amount_due_minor
      assert_equal 1_000, tender.received_minor
      assert_equal 1_250, tender.tendered_minor
      assert_equal 250, tender.change_minor
      assert_equal "COUNTER-1234", tender.receipt_reference
      assert_equal "fulfilled", order.reload.status
      assert_empty Orders::Payment.where(order:)
      assert_equal 1, Finance::LedgerEntry.where(order:, manual_tender: tender, type: "sale").count
    end

    test "rejects cash underpayment without committing checkout state" do
      order = create_walk_up_order

      result = AcceptManualTender.call(
        order:,
        actor: @actor,
        tendered_minor: 999,
        receipt_reference: nil,
        idempotency_key: "manual-tender-underpayment"
      )

      assert_predicate result, :failure?
      assert_equal "cash_underpayment", result.error.code
      assert_equal "pending_payment", order.reload.status
      assert_empty Orders::ManualTender.where(order:)
      assert_empty Finance::LedgerEntry.where(order:)
    end

    test "manual tender replay is a no-op" do
      order = create_walk_up_order
      subject = -> do
        AcceptManualTender.call(
          order:,
          actor: @actor,
          tendered_minor: 1_000,
          receipt_reference: "COUNTER-REPLAY",
          idempotency_key: "manual-tender-replay"
        )
      end

      assert_idempotent(subject, counter: -> { Orders::ManualTender.where(order:).count })
      assert_equal 1, Finance::LedgerEntry.where(order:, type: "sale").count
    end

    private

    def create_walk_up_order
      result = Orders::AdmissionSelections::Create.call(
        event: @event,
        buyer: core_users(:attendee),
        sales_channel: "walk_up",
        initiated_by: @actor,
        staff_attested: true,
        idempotency_key: "walk-up-checkout-#{SecureRandom.hex(6)}",
        selection: {
          items: @items,
          charge_currency: "ETB",
          phone: core_users(:attendee).phone
        }
      )
      assert_predicate result, :success?, result.error&.message
      result.value.order
    end
  end
end
