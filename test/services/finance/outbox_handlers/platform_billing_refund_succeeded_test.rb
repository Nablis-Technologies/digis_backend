# frozen_string_literal: true

require "test_helper"

module Finance
  module OutboxHandlers
    class PlatformBillingRefundSucceededTest < ActiveSupport::TestCase
      test "acknowledges cash refunds without trying to load a provider payment" do
        refund = Orders::Refund.new(id: "cash-refund", manual_tender_id: "cash-tender")
        event = Struct.new(:payload).new({ "refund_id" => refund.id })
        Orders::Refund.expects(:find).with(refund.id).returns(refund)
        Orders::Payment.expects(:find).never

        result = PlatformBillingRefundSucceeded.call(event:)

        assert_predicate result, :success?, result.error&.message
        assert_nil result.value
      end
    end
  end
end
