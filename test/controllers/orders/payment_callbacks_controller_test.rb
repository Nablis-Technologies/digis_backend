# frozen_string_literal: true

require "test_helper"

module Orders
  class PaymentCallbacksControllerTest < ActionDispatch::IntegrationTest
    test "accepts a verified provider callback without authentication" do
      event = Struct.new(:id, :payment_id, :status).new("event-id", "payment-id", "received")
      result = Core::BaseService::Result.success(event)
      Orders::RecordPaymentCallback.expects(:call).with(
        provider: "chapa", transaction_reference: "tx-ref", provider_reference: "ref-1",
        callback_status: "success"
      ).returns(result)

      get "/payments/chapa/callback", params: {
        trx_ref: "tx-ref", ref_id: "ref-1", status: "success"
      }

      assert_response :accepted
      assert_equal true, response.parsed_body.fetch("success")
      assert_equal "received", response.parsed_body.dig("data", "status")
      assert_equal "payment-id", response.parsed_body.dig("data", "payment_id")
    end

    test "acknowledges a Chapa browser return that has no transaction references" do
      get "/payments/chapa/callback"

      assert_response :accepted
      assert_equal "no-store", response.headers.fetch("Cache-Control")
      assert_equal true, response.parsed_body.fetch("success")
      assert_equal "pending", response.parsed_body.dig("data", "status")
      assert_equal true, response.parsed_body.dig("data", "refresh_required")
      assert_equal I18n.t("orders.payments.callbacks.pending"), response.parsed_body.fetch("message")
    end

    test "accepts V2 merchant and Chapa reference callback parameters" do
      event = Struct.new(:id, :payment_id, :status).new("event-id", "payment-id", "received")
      result = Core::BaseService::Result.success(event)
      Orders::RecordPaymentCallback.expects(:call).with(
        provider: "chapa", transaction_reference: "merchant-ref", provider_reference: "chapa-ref",
        callback_status: "success"
      ).returns(result)

      get "/payments/chapa/callback", params: {
        merchant_reference: "merchant-ref", chapa_reference: "chapa-ref", status: "success"
      }

      assert_response :accepted
    end
  end
end
