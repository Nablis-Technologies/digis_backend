# frozen_string_literal: true

require "test_helper"

module Events
  module Cancellation
    class ProcessManualTenderTest < ActiveSupport::TestCase
      include Commercial::GovernanceTestHelpers
      include Events::CancellationTestHelpers
      include BoxOffice::SalesTestHelpers

      setup do
        assert defined?(BoxOffice::Sales::Create), "box-office sale command is not implemented yet"
        assert defined?(Events::Cancellation::ProcessManualTender), "cash cancellation processor is not implemented yet"
        @event = events_events(:ready_listing)
        setup_box_office_sale_context
        @actor = core_users(:super_admin)
        sale = box_office_sale(
          tender: { type: "cash", tendered_minor: 1_000 },
          key: "cash-cancellation-#{SecureRandom.hex(4)}"
        )
        assert_predicate sale, :success?, sale.error&.message
        @manual_tender = sale.value.manual_tender
        @order = sale.value.order
        assert_empty Ticketing::Ticket.where(order_item_id: @order.order_items.select(:id))
      end

      test "event cancellation records cash refund obligation and waits for evidence" do
        cancellation = initiate_cancellation

        prepared = PrepareBatch.call(cancellation:)
        assert_predicate prepared, :success?, prepared.error&.message
        assert_equal 1, Events::EventCancellationManualTender.where(
          event_cancellation: cancellation, manual_tender: @manual_tender
        ).count

        result = ProcessManualTender.call(cancellation:)

        assert_predicate result, :success?, result.error&.message
        refund = Orders::Refund.find_by!(manual_tender: @manual_tender, event_cancellation: cancellation)
        assert_equal "manual_review", refund.status
        assert_nil refund.payment_id
        assert_equal "manual_review", Events::EventCancellationManualTender.find_by!(
          event_cancellation: cancellation, manual_tender: @manual_tender
        ).status
        assert_equal "processing", cancellation.reload.status
        assert_empty Ticketing::Ticket.where(order_item: refund.refund_items.sole.order_item)
      end

      test "failed manual-refund creation backs off before the snapshot is retried" do
        cancellation = initiate_cancellation
        prepared = PrepareBatch.call(cancellation:)
        assert_predicate prepared, :success?, prepared.error&.message
        now = Time.current.change(usec: 0)
        failure = Core::BusinessError.new(
          "temporary refund failure", code: "temporary_refund_failure", status: :conflict
        )

        Orders::CreateItemRefund.expects(:call).returns(Core::BaseService::Result.failure(failure))
        result = ProcessManualTender.call(cancellation:, now:)

        assert_predicate result, :success?, result.error&.message

        snapshot = Events::EventCancellationManualTender.find_by!(
          event_cancellation: cancellation, manual_tender: @manual_tender
        )
        assert_equal "pending", snapshot.status
        assert_equal now + ProcessManualTender::RETRY_DELAY, snapshot.next_retry_at

        early_retry = ProcessManualTender.call(cancellation:, now: now + 1.second)

        assert_predicate early_retry, :success?, early_retry.error&.message
        assert_nil early_retry.value
      end
    end
  end
end
