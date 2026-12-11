# frozen_string_literal: true

require "test_helper"

module Marketplace
  class FulfillSaleTest < ActiveSupport::TestCase
    include ResaleFulfillmentTestHelpers

    setup do
      setup_resale_fulfillment_context
    end

    test "fulfills a resale exactly once and replaces the seller generation" do
      subject = lambda do
        result = FulfillSale.call(listing: @listing, order: @order, payment: @payment)
        assert_predicate result, :success?, result.error&.errors&.inspect || result.error&.message
        result
      end

      assert_idempotent(subject, counter: -> { ResaleSale.where(resale_listing_id: @listing.id).count })

      sale = ResaleSale.find_by!(resale_listing_id: @listing.id)
      ticket = @ticket.reload
      buyer_generation = ticket.current_credential_generation.reload

      assert_equal "completed", sale.status
      assert_equal @payment.id, sale.accepted_payment_id
      assert_equal 2_500, sale.gross_amount_minor
      assert_equal 300, sale.marketplace_fee_minor
      assert_equal 2_200, sale.seller_proceeds_minor
      assert_equal 2_500, @order.reload.settlement_total_minor
      assert_equal "sold", @listing.reload.status
      assert_equal "fulfilled", @order.reload.status
      assert_equal "resale_purchase", ticket.current_acquisition_type
      assert_equal @buyer.id, ticket.owner_user_id
      assert_equal @order_item.id, ticket.current_acquisition_order_item_id
      assert_equal 2_500, ticket.current_acquisition_product_value_minor
      assert_equal 1, ticket.completed_resale_count
      assert_equal @seller_generation.version + 1, buyer_generation.version
      assert_equal "group", buyer_generation.mode
      assert_equal "active", buyer_generation.status
      assert_equal "revoked", @seller_generation.reload.status
      assert_equal "active", buyer_generation.credentials.sole.status
      assert_not ticket.package_suspended?
      assert_empty ticket.admission_slots.reload.select(&:assigned_user_id)

      ledger = SellerLedgerEntry.where(resale_sale_id: sale.id).order(:type).to_a
      assert_equal [ "marketplace_fee", "resale_proceeds" ], ledger.map(&:type)
      assert_equal [ -300, 2_500 ], ledger.map(&:amount_minor)
      assert_empty Finance::LedgerEntry.where(event_id: @event.id, order_id: @order.id)
      assert_empty Catalog::InventoryReservation.where(order_item_id: @order_item.id)
      assert_empty Catalog::VenueCapacityReservation.where(order_item_id: @order_item.id)
      assert_equal "committed", Ticketing::PurchaseLimitAllocation.find_by!(
        registration_id: @order_item.registration_id
      ).status
      assert_equal 1, Core::AuditLog.where(
        action: "marketplace.resale_sale.completed", auditable_id: sale.id
      ).count
      assert_equal 1, Core::OutboxEvent.where(
        event_type: "marketplace.resale_sale.completed", aggregate_id: sale.id
      ).count
    end

    test "locks the ticket type and checkout before locking the listing" do
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
        statements << payload[:sql]
      end

      result = FulfillSale.call(listing: @listing, order: @order, payment: @payment)

      assert_predicate result, :success?, result.error&.message
      ticket_type_lock_index = statements.index do |sql|
        sql.match?(/FROM\s+"ticketing_ticket_types".*FOR UPDATE/i)
      end
      checkout_lock_index = statements.index { |sql| sql.include?("pg_advisory_xact_lock") }
      listing_lock_index = statements.index do |sql|
        sql.match?(/FROM\s+"marketplace_resale_listings".*FOR UPDATE/i)
      end

      assert_not_nil ticket_type_lock_index, "expected the ticket-type policy lock"
      assert_not_nil checkout_lock_index, "expected the shared checkout advisory lock"
      assert_not_nil listing_lock_index, "expected the resale-listing lock"
      assert_operator ticket_type_lock_index, :<, checkout_lock_index
      assert_operator checkout_lock_index, :<, listing_lock_index
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    test "rejects a succeeded payment that was not accepted" do
      @payment.update_columns(accepted_at: nil)

      result = FulfillSale.call(listing: @listing, order: @order, payment: @payment)

      assert_predicate result, :failure?
      assert_equal "payment_not_accepted", result.error.code
      assert_equal "reserved", @listing.reload.status
      assert_equal @owner.id, @ticket.reload.owner_user_id
      assert_equal 0, @ticket.reload.completed_resale_count
      assert_empty ResaleSale.where(resale_listing_id: @listing.id)
    end

    test "rolls back the complete transfer when audit publication fails" do
      failure = Core::BaseService::Result.failure(
        Core::BusinessError.new("audit unavailable", code: "audit_unavailable", status: :service_unavailable)
      )
      audit_success = Core::BaseService::Result.success(nil)
      Core::Audit::Record.expects(:call).twice.returns(audit_success, failure)

      result = FulfillSale.call(listing: @listing, order: @order, payment: @payment)

      assert_predicate result, :failure?
      assert_equal "audit_unavailable", result.error.code
      assert_equal "reserved", @listing.reload.status
      assert_equal @owner.id, @ticket.reload.owner_user_id
      assert_equal "primary_purchase", @ticket.reload.current_acquisition_type
      assert_equal 0, @ticket.reload.completed_resale_count
      assert_empty ResaleSale.where(resale_listing_id: @listing.id)
      assert_empty SellerLedgerEntry.where(event_id: @event.id)
      assert_equal "reserved", Ticketing::PurchaseLimitAllocation.find_by!(
        registration_id: @order_item.registration_id
      ).status
      assert_predicate @ticket.reload, :package_suspended?
    end

    test "the Orders fulfillment boundary uses resale fulfillment without ticket issuance" do
      result = Orders::FulfillOrder.call(order: @order, payment: @payment)

      assert_predicate result, :success?, result.error&.errors&.inspect || result.error&.message
      assert ResaleSale.exists?(resale_listing_id: @listing.id)
      assert_empty Ticketing::Ticket.where(order_item_id: @order_item.id)
      assert_empty Core::OutboxEvent.where(
        aggregate_id: @order.id, event_type: "orders.payment.fulfilled"
      )
    end

    test "fulfills a resale when ticket type has no purchase limit configured" do
      @ticket_type.update_columns(max_packages_per_user: nil)
      Ticketing::PurchaseLimitAllocation.where(registration_id: @order_item.registration_id).delete_all

      result = FulfillSale.call(listing: @listing, order: @order, payment: @payment)

      assert_predicate result, :success?, result.error&.errors&.inspect || result.error&.message
      assert_equal "sold", @listing.reload.status
      assert_equal "fulfilled", @order.reload.status
      assert_equal @buyer.id, @ticket.reload.owner_user_id
    end
  end

  class AssignedSeatFulfillSaleTest < ActiveSupport::TestCase
    include ResaleFulfillmentTestHelpers

    setup { setup_resale_fulfillment_context(assigned_seating: true) }

    test "resale preserves the seat assignment on the same durable admission slot" do
      before = Ticketing::AdmissionSlotSeatAssignment.order(:admission_slot_id).pluck(:id)

      result = FulfillSale.call(listing: @listing, order: @order, payment: @payment)

      assert_predicate result, :success?, result.error&.errors&.inspect || result.error&.message
      assignments = Ticketing::AdmissionSlotSeatAssignment.includes(:event_seat_reservation, admission_slot: :ticket)
        .order(:admission_slot_id).to_a
      assert_equal before, assignments.map(&:id)
      assert assignments.all? { |assignment| assignment.admission_slot.ticket_id == @ticket.id }
      assert assignments.all?(&:assigned?)
      assert assignments.all? { |assignment| assignment.event_seat_reservation.committed? }
      assert_equal @buyer.id, @ticket.reload.owner_user_id
    end
  end
end
