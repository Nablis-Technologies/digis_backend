# frozen_string_literal: true

require "test_helper"

module Orders
  class RefundsControllerTest < ActionDispatch::IntegrationTest
    include Core::AuthTestHelpers
    include Orders::RefundApiTestHelpers

    setup do
      @refund = create_api_refund
      @other_refund = create_api_refund(buyer: core_users(:support))
    end

    test "buyer can see only safe refund status fields" do
      get "/refunds/#{@refund.id}", headers: user_headers, as: :json

      assert_response :success
      data = response.parsed_body.fetch("data")
      assert_equal @refund.id, data.fetch("id")
      assert_equal 1_000, data.fetch("amount_minor")
      assert_equal "ETB", data.fetch("currency")
      assert_equal "succeeded", data.fetch("status")
      assert_equal "event_cancellation", data.fetch("reason_code")
      assert data.key?("created_at")
      assert data.key?("updated_at")
      %w[payment_id provider_reference provider_fee_minor provider_fee_currency pending_reason next_retry_at].each do |key|
        assert_not data.key?(key), "buyer response leaked #{key}"
      end
    end

    test "buyer refund index is scoped to the buyer" do
      get "/refunds", headers: user_headers, as: :json

      assert_response :success
      assert_equal [ @refund.id ], response.parsed_body.fetch("data").pluck("id")
      assert_not_includes response.body, @other_refund.id
    end

    test "unrelated user cannot view a refund" do
      get "/refunds/#{@refund.id}", headers: { "Authorization" => "Bearer #{issue_token(:support)}" }, as: :json

      assert_response :forbidden
    end

    test "buyer can view and list a cash refund through its manual tender" do
      order = Orders::Order.create!(
        event: @refund.payment.order.event,
        buyer_user: core_users(:attendee),
        sales_channel: "walk_up",
        status: "draft",
        charge_currency: "ETB",
        commercial_signature: "a" * 64,
        subtotal_minor: 900, discount_minor: 0, subsidy_minor: 0, fee_minor: 0,
        tax_minor: 0, adjustment_minor: 0, total_minor: 900,
        settlement_currency: "ETB", settlement_total_minor: 900, exchange_rate: 1,
        exchange_rate_source: "same_currency", exchange_rate_expires_at: 10.minutes.from_now,
        expires_at: 10.minutes.from_now, idempotency_key_digest: SecureRandom.hex(32),
        creation_request_digest: SecureRandom.hex(32)
      )
      product = Catalog::EventProduct.create!(
        event: order.event, name: "Cash refund item #{SecureRandom.hex(3)}", type: "merchandise",
        status: "active", inventory_mode: "unlimited"
      )
      item = order.order_items.create!(
        event_product: product, name_snapshot: product.name, type_snapshot: "merchandise", quantity: 1,
        base_currency: "ETB", base_unit_amount_minor: 900, charge_currency: "ETB",
        charge_unit_amount_minor: 900, exchange_rate: 1, discount_minor: 0,
        total_minor: 900, fulfillment_status: "fulfilled"
      )
      order.update!(status: "pending_payment")
      tender = Orders::ManualTender.create!(
        order:, accepted_by: core_users(:super_admin), status: "accepted", tendered_minor: 900,
        amount_due_minor: 900, received_minor: 900, change_minor: 0, currency: "ETB",
        idempotency_key_digest: SecureRandom.hex(32), request_digest: SecureRandom.hex(32),
        accepted_at: Time.current
      )
      order.update!(status: "fulfilled", paid_at: Time.current)
      refund = Orders::Refund.create!(
        manual_tender: tender, type: "item_refund", idempotency_key: "refund-api-cash-#{SecureRandom.hex(4)}",
        amount_minor: 900, currency: "ETB", status: "manual_review", reason_code: "legal_remedy"
      )
      Orders::RefundItem.create!(refund:, order_item: item, quantity: 1, subtotal_minor: 900, amount_minor: 900)

      get "/refunds/#{refund.id}", headers: user_headers, as: :json

      assert_response :success
      assert_equal refund.id, response.parsed_body.dig("data", "id")
      refute response.parsed_body.dig("data").key?("manual_tender_id")

      get "/refunds", headers: user_headers, as: :json

      assert_response :success
      assert_includes response.parsed_body.fetch("data").pluck("id"), refund.id
    end
  end
end
