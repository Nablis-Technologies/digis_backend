# frozen_string_literal: true

require "test_helper"

module BoxOffice
  module Sales
    class CreateTest < ActiveSupport::TestCase
      include Commercial::GovernanceTestHelpers
      include BoxOffice::SalesTestHelpers

      setup do
        assert defined?(BoxOffice::Sales::Create), "box-office sale command is not implemented yet"
        setup_box_office_sale_context
      end

      test "box_office_requires_sale_permission_and_attendee_phone" do
        denied = box_office_sale(
          actor: core_users(:attendee),
          tender: { type: "cash", tendered_minor: 1_000 }
        )
        missing_phone = box_office_sale(
          phone: nil,
          tender: { type: "cash", tendered_minor: 1_000 }
        )

        assert_predicate denied, :failure?
        assert_equal "box_office_sale_unauthorized", denied.error.code
        assert_predicate missing_phone, :failure?
        assert_equal "attendee_phone_required", missing_phone.error.code
        assert_empty Orders::Order.where(event: @event)
        assert_empty Ticketing::Registration.where(event: @event)
      end

      test "event manager can accept a walk-up sale without a global organizer role" do
        manager = core_users(:support)
        Events::EventStaffAssignment.create!(
          event_id: @event.id, user_id: manager.id, organization_id: @event.organization_id,
          role: "manager", status: "active"
        )
        result = box_office_sale(
          actor: manager,
          tender: { type: "cash", tendered_minor: 1_000 },
          key: "box-office-event-manager"
        )

        assert_predicate result, :success?, result.error&.message
        assert_equal manager.id, result.value.order.initiated_by_id
        assert_equal manager.id, result.value.manual_tender.accepted_by_id
      end

      test "scanner-only staff cannot accept walk-up sales" do
        scanner = core_users(:attendee)
        Events::EventStaffAssignment.create!(
          event_id: @event.id, user: scanner, organization_id: @event.organization_id,
          role: "scanner", status: "active"
        )

        result = box_office_sale(
          actor: scanner,
          tender: { type: "cash", tendered_minor: 1_000 },
          key: "box-office-scanner-denied"
        )

        assert_predicate result, :failure?
        assert_equal "box_office_sale_unauthorized", result.error.code
        assert_empty Orders::Order.where(event: @event, initiated_by: scanner)
      end

      test "walk_up_resolves_shadow_identity_without_verifying_phone" do
        result = box_office_sale(
          tender: { type: "cash", tendered_minor: 1_000, receipt_reference: "CASH-1234" },
          key: "box-office-shadow-identity"
        )

        assert_predicate result, :success?, result.error&.message
        order = result.value.order
        tender = result.value.manual_tender
        buyer = order.buyer_user
        assert_equal "walk_up", order.sales_channel
        assert_equal @actor.id, order.initiated_by_id
        assert_equal "251911#{@phone.last(6)}", Core::PhoneIdentity::ResolveOrCreate.normalize(buyer.phone)
        assert_nil buyer.verified_at
        assert_nil buyer.password_digest
        assert_equal "fulfilled", order.status
        assert_equal "walk_up", order.order_items.includes(:registration).sole.registration.source
        assert_equal @actor.id, tender.accepted_by_id
        assert_equal "CASH-1234", tender.receipt_reference
        assert_empty Orders::Payment.where(order:)
      end

      test "walk_up_can_sell_to_an_existing_phone_account_without_changing_verification" do
        attendee = core_users(:attendee)
        verified_at = attendee.verified_at
        result = box_office_sale(
          phone: attendee.phone,
          tender: { type: "cash", tendered_minor: 1_000 },
          key: "box-office-existing-account"
        )

        assert_predicate result, :success?, result.error&.message
        assert_equal attendee.id, result.value.order.buyer_user_id
        assert_equal verified_at, attendee.reload.verified_at
      end

      test "cash_tender_records_due_and_change" do
        result = box_office_sale(
          tender: { type: "cash", tendered_minor: 1_250 },
          key: "box-office-cash-change"
        )

        assert_predicate result, :success?, result.error&.message
        tender = result.value.manual_tender
        assert_equal 1_000, tender.amount_due_minor
        assert_equal 1_000, tender.received_minor
        assert_equal 1_250, tender.tendered_minor
        assert_equal 250, tender.change_minor
        assert_equal "ETB", tender.currency
      end

      test "underpayment_is_rejected_without_commit" do
        orders_before = Orders::Order.count
        registrations_before = Ticketing::Registration.count

        result = box_office_sale(
          tender: { type: "cash", tendered_minor: 999 },
          key: "box-office-underpayment"
        )

        assert_predicate result, :failure?
        assert_equal "cash_underpayment", result.error.code
        assert_equal orders_before, Orders::Order.count
        assert_equal registrations_before, Ticketing::Registration.count
        assert_empty Orders::ManualTender.all
        assert_empty Finance::LedgerEntry.where(event: @event)
      end

      test "cash_replay_is_noop" do
        key = "box-office-cash-replay"
        subject = -> do
          box_office_sale(tender: { type: "cash", tendered_minor: 1_000 }, key:)
        end

        assert_idempotent(subject, counter: -> { Orders::ManualTender.count })
      end

      test "reusing a cashier key with a different attendee phone conflicts" do
        key = "box-office-cash-phone-conflict"
        first = box_office_sale(
          tender: { type: "cash", tendered_minor: 1_000 }, key:
        )
        second = box_office_sale(
          phone: "+251912345678",
          tender: { type: "cash", tendered_minor: 1_000 }, key:
        )

        assert_predicate first, :success?, first.error&.message
        assert_predicate second, :failure?
        assert_equal "idempotency_conflict", second.error.code
        assert_equal 1, Orders::Order.where(event: @event, initiated_by: @actor, sales_channel: "walk_up").count
      end

      test "chapa_tender_waits_for_provider_verification" do
        Payments::Providers::Registry.register(
          "chapa",
          Payments::Providers::FakePaymentProvider.new(outcomes: {
            create: [ Payments::Providers::Result.unknown(
              provider_reference: "box-office-#{SecureRandom.hex(5)}",
              checkout_url: "https://checkout.chapa.global/test/payment/hosted/TESTBOX"
            ) ]
          })
        )

        result = box_office_sale(
          tender: { type: "chapa", payment_method: "telebirr" },
          key: "box-office-chapa-pending"
        )

        assert_predicate result, :success?, result.error&.message
        assert_equal "pending_payment", result.value.order.status
        assert_equal "processing", result.value.payment.status
        assert_match(%r{\Ahttps://checkout\.chapa\.global/}, result.value.payment.checkout_url)
        assert_nil result.value.manual_tender
        assert_empty Ticketing::Ticket.where(order_item: result.value.order.order_items)
        assert_empty Finance::LedgerEntry.where(order: result.value.order)
      end

      test "cash sale rolls back when admission selection requires organizer approval" do
        @product.ticket_type.update!(approval_mode: "manual")
        orders_before = Orders::Order.count
        registrations_before = Ticketing::Registration.count

        result = box_office_sale(
          tender: { type: "cash", tendered_minor: 1_000 },
          key: "box-office-manual-approval"
        )

        assert_predicate result, :failure?
        assert_equal "sale_not_checkoutable", result.error.code
        assert_equal orders_before, Orders::Order.count
        assert_equal registrations_before, Ticketing::Registration.count
        assert_empty Orders::ManualTender.all
        assert_empty Finance::LedgerEntry.where(event: @event)
      end
    end
  end
end
