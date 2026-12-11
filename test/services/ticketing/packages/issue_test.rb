# frozen_string_literal: true

require "test_helper"

module Ticketing
  module Packages
    class IssueTest < ActiveSupport::TestCase
      include ActiveJob::TestHelper
      include Catalog::SeatReservationTestHelpers

      setup do
        create_messaging_policy
        @event = events_events(:ready_listing)
        @buyer = core_users(:attendee)
        @manager = core_users(:super_admin)
        @product = create_ticket_product(admissions_per_unit: 3)
        @registration = create_registration
      end

      test "issues one package and complete slot set once" do
        item = create_fulfilled_order_item

        first = Ticketing::Packages::Issue.call(order_item: item, unit_number: 1)
        second = Ticketing::Packages::Issue.call(order_item: item, unit_number: 1)

        assert_predicate first, :success?, first.error&.message
        assert_predicate second, :success?, second.error&.message
        assert_equal first.value.id, second.value.id
        assert_equal [ 1, 2, 3 ], first.value.admission_slots.order(:position).pluck(:position)
        assert_equal "group", first.value.current_credential_generation.mode
        assert_equal "active", first.value.credentials.sole.status
        assert_not_empty first.value.credentials.sole.qr_token
        assert_match(/\A[23456789CFGHJKMNPQRVWX]{8}\z/, first.value.credentials.sole.lookup_code)
        assert_equal 1, Ticketing::AttendeeIndexEntry.where(ticket_id: first.value.id).count
        assert_equal 1, Core::OutboxEvent.where(
          aggregate_id: first.value.id, event_type: "ticketing.package_issued"
        ).count
      end

      test "assigns committed seats to admission slots in the issuance transaction" do
        setup_seat_checkout(admissions_per_unit: 2, quantity: 1, seat_count: 2)
        prepare_seat_order_for_fulfillment!
        event = Core::Outbox::Publish.call(
          topic: "orders",
          event_type: "orders.payment.fulfilled",
          aggregate: @seat_order,
          payload: {
            order_id: @seat_order.id,
            order_item_ids: [ @seat_order_item.id ],
            gift_order_item_ids: [],
            event_id: @seat_event.id
          },
          idempotency_key: "seated-order-fulfilled-#{@seat_order.id}"
        ).value

        result = Ticketing::OutboxHandlers::OrderFulfilled.call(event:)

        assert_predicate result, :success?, result.error&.message
        ticket = Ticketing::Ticket.find_by!(order_item: @seat_order_item, unit_number: 1)
        assignments = Ticketing::AdmissionSlotSeatAssignment.where(admission_slot: ticket.admission_slots)
        assert_equal 2, assignments.count
        assert_equal ticket.admission_slots.order(:position).pluck(:position),
          assignments.joins(:admission_slot).order("ticketing_admission_slots.position")
            .pluck("ticketing_admission_slots.position")
        assert_equal %w[committed committed], Catalog::EventSeatReservation.where(
          order_item: @seat_order_item
        ).order(:admission_position).pluck(:status)
      end

      test "issues a GA date from a mixed seated product without requiring another date's seat" do
        setup_seat_checkout(admissions_per_unit: 1, quantity: 1, seat_count: 1, create_order: false)
        ticket_type = @seat_product.ticket_type
        ticket_type.update!(date_selection: "choose_one")
        ga_date = @seat_event.event_dates.create!(
          starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours, status: "scheduled"
        )
        @seat_product.product_accesses.create!(
          event_date: ga_date, type: "venue", seating_mode: "general_admission"
        )
        registration = Ticketing::Registration.create!(
          event: @seat_event, ticket_type:, user: @buyer, created_by: @buyer,
          source: "self_service", identity_digest: SecureRandom.hex(32),
          package_quantity: 1, admissions_per_unit_snapshot: 1, party_size: 1,
          selected_event_date: ga_date, status: "confirmed", submitted_at: Time.current,
          confirmed_at: Time.current
        )
        order = Orders::Order.create!(
          event: @seat_event, buyer_user: @buyer, sales_channel: "online", status: "draft",
          charge_currency: "ETB", commercial_signature: "a" * 64,
          subtotal_minor: 1_000, discount_minor: 0, subsidy_minor: 0, fee_minor: 0, tax_minor: 0,
          adjustment_minor: 0, total_minor: 1_000, settlement_currency: "ETB",
          settlement_total_minor: 1_000, exchange_rate: 1, exchange_rate_source: "same_currency",
          exchange_rate_expires_at: 10.minutes.from_now, expires_at: 10.minutes.from_now,
          idempotency_key_digest: SecureRandom.hex(32), creation_request_digest: SecureRandom.hex(32)
        )
        item = order.order_items.create!(
          event_product: @seat_product, registration:, name_snapshot: @seat_product.name,
          type_snapshot: "ticket", quantity: 1, admissions_per_unit_snapshot: 1,
          base_currency: "ETB", base_unit_amount_minor: 1_000, charge_currency: "ETB",
          charge_unit_amount_minor: 1_000, exchange_rate: 1, discount_minor: 0,
          total_minor: 1_000, fulfillment_status: "pending"
        )
        order.update_columns(status: "fulfilled", paid_at: Time.current)
        item.update_columns(fulfillment_status: "fulfilled")

        result = Ticketing::Packages::Issue.call(order_item: item, unit_number: 1)

        assert_predicate result, :success?, result.error&.message
        assert_empty Ticketing::AdmissionSlotSeatAssignment.where(admission_slot_id: result.value.admission_slots)
      end

      test "assigns every reserved package unit and admission position through order fulfillment" do
        setup_seat_checkout(admissions_per_unit: 2, quantity: 2, seat_count: 4)
        prepare_seat_order_for_fulfillment!
        event = Core::Outbox::Publish.call(
          topic: "orders",
          event_type: "orders.payment.fulfilled",
          aggregate: @seat_order,
          payload: {
            order_id: @seat_order.id,
            order_item_ids: [ @seat_order_item.id ],
            gift_order_item_ids: [],
            event_id: @seat_event.id
          },
          idempotency_key: "seated-multi-unit-fulfilled-#{@seat_order.id}"
        ).value

        result = Prosopite.pause do
          Ticketing::OutboxHandlers::OrderFulfilled.call(event:)
        end

        assert_predicate result, :success?, result.error&.message
        tickets = Ticketing::Ticket.where(order_item: @seat_order_item).order(:unit_number).to_a
        assert_equal [ 1, 2 ], tickets.map(&:unit_number)
        assignments = Ticketing::AdmissionSlotSeatAssignment.joins(:event_seat_reservation, :admission_slot)
          .where(ticketing_admission_slots: { ticket_id: tickets.map(&:id) })
        assert_equal({ 1 => 2, 2 => 2 }, assignments.group("catalog_event_seat_reservations.package_unit_number").count)
      end

      test "issues a confirmed registration as a free package" do
        result = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)

        assert_predicate result, :success?, result.error&.message
        ticket = result.value
        assert_equal @registration.id, ticket.registration_id
        assert_nil ticket.order_item_id
        assert_equal "free_registration", ticket.current_acquisition_type
        assert_equal 0, ticket.current_acquisition_product_value_minor
        assert_equal @buyer.id, ticket.owner_user_id
      end

      test "issues every missing unit through the registration command" do
        result = Ticketing::Registrations::IssuePackages.call(registration_id: @registration.id)

        assert_predicate result, :success?, result.error&.message
        assert result.value.complete
        assert_equal [ 1 ], result.value.tickets.map(&:unit_number)
      end

      test "leaves the group credential pending when a personal requirement is incomplete" do
        create_pending_personal_requirement

        result = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)

        assert_predicate result, :success?, result.error&.message
        credential = result.value.credentials.sole
        assert_equal "pending_requirements", credential.status
        assert_nil credential.qr_token
        assert_nil credential.lookup_code
        assert_empty Ticketing::AttendeeIndexEntry.where(credential_id: credential.id)
      end

      test "replaying package issuance activates a pending credential after its requirement is accepted" do
        @registration.update!(admissions_per_unit_snapshot: 1, party_size: 1)
        version = create_pending_personal_requirement
        first = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)
        acceptance = Ticketing::Consent::BuildRequirements.call(
          registration: @registration,
          actor: @buyer,
          acceptances: (1..@registration.admissions_per_unit_snapshot).map do |admission_position|
            {
              consent_document_version_id: version.id,
              package_unit_number: 1,
              admission_position:,
              request_uuid: SecureRandom.uuid,
              acceptance_method: "otp",
              content_sha256: version.content_sha256,
              idempotency_key: "accept-replayed-package-requirement-#{admission_position}-#{SecureRandom.hex(5)}"
            }
          end
        )

        assert_predicate first, :success?, first.error&.message
        assert_predicate acceptance, :success?, acceptance.error&.message
        assert_equal "pending_requirements", first.value.current_credential_generation.credentials.sole.status
        assert_empty Ticketing::RegistrationConsentRequirement.where(
          registration: @registration, consent_document_version: version, status: "pending"
        )
        assert_equal "qr", @product.ticket_type.reload.entry_validation_mode

        replay = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)

        assert_predicate replay, :success?, replay.error&.message
        assert_equal first.value.id, replay.value.id
        credential = replay.value.current_credential_generation.credentials.sole
        assert_equal "active", credential.status
        assert_predicate credential.qr_token, :present?
        assert_equal 1, Ticketing::AttendeeIndexEntry.where(credential_id: credential.id).count
      end

      test "does not activate an existing credential after the event is cancelled" do
        @registration.update!(admissions_per_unit_snapshot: 1, party_size: 1)
        version = create_pending_personal_requirement
        first = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)
        acceptance = Ticketing::Consent::BuildRequirements.call(
          registration: @registration,
          actor: @buyer,
          acceptances: [ {
            consent_document_version_id: version.id,
            package_unit_number: 1,
            admission_position: 1,
            request_uuid: SecureRandom.uuid,
            acceptance_method: "otp",
            content_sha256: version.content_sha256,
            idempotency_key: "accept-cancelled-package-requirement-#{SecureRandom.hex(5)}"
          } ]
        )
        assert_predicate first, :success?, first.error&.message
        assert_predicate acceptance, :success?, acceptance.error&.message
        @event.update!(status: "cancelled")

        replay = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)

        assert_predicate replay, :success?, replay.error&.message
        credential = replay.value.current_credential_generation.credentials.sole
        assert_equal "pending_requirements", credential.status
        assert_nil credential.qr_token
        assert_empty Ticketing::AttendeeIndexEntry.where(credential_id: credential.id)
      end

      test "rejects an order item before fulfillment" do
        item = create_order_item

        result = Ticketing::Packages::Issue.call(order_item: item, unit_number: 1)

        assert_predicate result, :failure?
        assert_equal "ticket_source_not_fulfillable", result.error.code
        assert_empty Ticketing::Ticket.where(order_item_id: item.id)
      end

      test "does not issue a registration package after event cancellation" do
        @event.update!(status: "cancelled")

        result = Ticketing::Packages::Issue.call(registration: @registration, unit_number: 1)

        assert_predicate result, :failure?
        assert_equal "event_cancelled", result.error.code
        assert_empty Ticketing::Ticket.where(registration_id: @registration.id)
      end

      test "dispatches package delivery through the registered handler" do
        item = create_fulfilled_order_item
        ticket = Ticketing::Packages::Issue.call(order_item: item, unit_number: 1).value
        event = Core::OutboxEvent.find_by!(aggregate_id: ticket.id, event_type: "ticketing.package_issued")

        delivered = nil
        previous_sender = Rails.application.config.x.credential_delivery_sender
        Rails.application.config.x.credential_delivery_sender = lambda do |**details|
          delivered = details
        end

        begin
          dispatch = Core::Outbox::Dispatch.call(event_id: event.id)
        ensure
          Rails.application.config.x.credential_delivery_sender = previous_sender
        end

        assert_predicate dispatch, :success?, dispatch.error&.message
        assert_not_nil event.reload.published_at
        assert_equal(
          { ticket_id: ticket.id, version: 1, idempotency_key: event.idempotency_key },
          delivered
        )
        notification = Messaging::Notification.find_by!(source: ticket, notification_type: "ticket_issued")
        assert_equal ticket.owner_user_id, notification.user_id
      end

      test "replaying the order fulfillment handler does not issue duplicate tickets" do
        item = create_fulfilled_order_item(quantity: 2)
        event = Core::Outbox::Publish.call(
          topic: "orders",
          event_type: "orders.payment.fulfilled",
          aggregate: item.order,
          payload: { order_id: item.order_id, order_item_ids: [ item.id ] },
          idempotency_key: "orders-fulfilled-for-ticketing-#{item.order_id}"
        ).value

        subject = -> { Rails.application.config.x.outbox_handlers.fetch(event.event_type).call(event) }
        assert_idempotent(subject, counter: -> { Ticketing::Ticket.where(order_item_id: item.id).count })

        assert_equal [ 1, 2 ], Ticketing::Ticket.where(order_item_id: item.id).order(:unit_number).pluck(:unit_number)
      end

      test "replaying registration issuance does not issue duplicate tickets" do
        event = Core::Outbox::Publish.call(
          topic: "ticketing",
          event_type: "ticketing.registration.issuance_ready",
          aggregate: @registration,
          payload: { registration_id: @registration.id },
          idempotency_key: "registration-issuance-ready-#{@registration.id}"
        ).value

        subject = -> { Rails.application.config.x.outbox_handlers.fetch(event.event_type).call(event) }
        assert_idempotent(subject, counter: -> { Ticketing::Ticket.where(registration_id: @registration.id).count })

        assert_equal 1, Ticketing::Ticket.where(registration_id: @registration.id).count
      end

      private

      def create_ticket_product(admissions_per_unit:)
        product = Catalog::Products::CreateDraft.call(
          event: @event,
          actor: @manager,
          product_attributes: { name: "Issue ticket #{SecureRandom.hex(4)}", type: "ticket" },
          ticket_type_attributes: {
            audience: "public",
            approval_mode: "automatic",
            date_selection: "fixed",
            admissions_per_unit:
          },
          inventory_configuration: { mode: "unlimited" }
        ).value
        event_date = @event.event_dates.create!(
          starts_at: 2.days.from_now,
          ends_at: 2.days.from_now + 4.hours,
          status: "scheduled"
        )
        product.product_accesses.create!(event_date:, type: "venue", usage_limit: 1)
        product
      end

      def create_registration
        Ticketing::Registration.create!(
          event: @event,
          ticket_type: @product.ticket_type,
          user: @buyer,
          created_by: @buyer,
          source: "self_service",
          identity_digest: SecureRandom.hex(32),
          package_quantity: 1,
          admissions_per_unit_snapshot: 3,
          party_size: 3,
          status: "confirmed",
          submitted_at: Time.current,
          confirmed_at: Time.current
        )
      end

      def create_order(quantity: 1)
        total = 3_000 * quantity
        Orders::Order.create!(
          event: @event,
          buyer_user: @buyer,
          sales_channel: "online",
          status: "draft",
          charge_currency: "ETB",
          commercial_signature: "a" * 64,
          subtotal_minor: total,
          discount_minor: 0,
          subsidy_minor: 0,
          fee_minor: 0,
          tax_minor: 0,
          adjustment_minor: 0,
          total_minor: total,
          settlement_currency: "ETB",
          settlement_total_minor: total,
          exchange_rate: 1,
          exchange_rate_source: "same_currency",
          exchange_rate_expires_at: 10.minutes.from_now,
          expires_at: 10.minutes.from_now,
          idempotency_key_digest: SecureRandom.hex(32),
          creation_request_digest: SecureRandom.hex(32)
        )
      end

      def create_order_item(quantity: 1)
        order = create_order(quantity:)
        order.order_items.create!(
          event_product: @product,
          registration: @registration,
          name_snapshot: @product.name,
          type_snapshot: "ticket",
          quantity:,
          admissions_per_unit_snapshot: 3,
          base_currency: "ETB",
          base_unit_amount_minor: 3_000,
          charge_currency: "ETB",
          charge_unit_amount_minor: 3_000,
          exchange_rate: 1,
          discount_minor: 0,
          total_minor: 3_000 * quantity,
          fulfillment_status: "pending"
        )
      end

      def create_fulfilled_order_item(quantity: 1)
        item = create_order_item(quantity:)
        item.order.update_columns(status: "fulfilled", paid_at: Time.current)
        item.update!(fulfillment_status: "fulfilled")
        item.reload
      end

      def create_pending_personal_requirement
        Core::DataRetentionPolicy.find_or_create_by!(category: "consent_evidence", status: "active") do |policy|
          policy.version = 1
          policy.retention_days = 30
          policy.action = "erase_payload"
          policy.effective_at = 1.minute.ago
          policy.created_by = @manager
        end

        document = Events::ConsentDocument.create!(
          event: @event,
          name: "Personal requirement #{SecureRandom.hex(4)}",
          type: "liability_waiver",
          created_by: @manager
        )
        version = document.versions.create!(
          version: 1,
          title: "Personal terms",
          body: "Personal terms body",
          content_sha256: Events::ConsentDocumentVersion.content_sha256_for(
            type: document.type, title: "Personal terms", body: "Personal terms body"
          ),
          required: true,
          acceptance_scope: "admission_slot",
          status: "draft",
          created_by: @manager
        )
        version.update!(status: "published", published_by: @manager, published_at: Time.current)
        Ticketing::RegistrationConsentRequirement.create!(
          registration: @registration,
          consent_document_version: version,
          required: true,
          acceptance_scope: "admission_slot",
          package_unit_number: 1,
          admission_position: 1,
          status: "pending",
          required_reason: "initial_submission",
          required_by: @manager,
          required_at: Time.current
        )
        version
      end
    end
  end
end

module Ticketing
  module Packages
    class GiftIssueGuardTest < ActiveSupport::TestCase
      include Orders::GiftPurchaseTestHelpers

      setup do
        setup_gift_purchase_context
      end

      test "does not issue a gift package before the recipient completes the claim" do
        result = Issue.call(order_item: @gift_order_item, unit_number: 1)

        assert_predicate result, :failure?
        assert_equal "gift_claim_required", result.error.code
        assert_empty Ticketing::Ticket.where(order_item_id: @gift_order_item.id)
      end
    end
  end
end
