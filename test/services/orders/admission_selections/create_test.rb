# frozen_string_literal: true

require "test_helper"

module Orders
  module AdmissionSelections
    class CreateTest < ActiveSupport::TestCase
      include Commercial::GovernanceTestHelpers
      include Ticketing::ConsentTestHelpers

      setup do
        @event = events_events(:draft_concert)
        @buyer = core_users(:attendee)
        @actor = core_users(:super_admin)
        @quoted_at = Time.current.change(usec: 0)
        create_messaging_policy
        create_checkout_terms
        @event_date = @event.event_dates.create!(
          name: "Admission selection date #{SecureRandom.hex(3)}",
          starts_at: @quoted_at + 1.day,
          ends_at: @quoted_at + 1.day + 2.hours,
          status: "scheduled"
        )
      end

      test "assigned checkout creates a seat hold for every admission slot" do
        product, event_date, seat_ids = create_assigned_seated_ticket
        assignments = seat_assignments(event_date, seat_ids)

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 2, answers: [], consents: [],
                     seat_assignments: assignments } ],
          key: "assigned-checkout-#{SecureRandom.hex(5)}"
        )

        assert_predicate result, :success?, error_detail(result)
        item = result.value.order.order_items.sole
        reservations = Catalog::EventSeatReservation.where(order_item: item).order(:package_unit_number,
                                                                                   :admission_position)
        assert_equal 4, reservations.count
        assert_equal 2, reservations.where(package_unit_number: 1).count
        assert_equal 2, reservations.where(package_unit_number: 2).count
        assert_equal "held", reservations.first.status
        assert Events::EventDateSeatMap.find_by!(event_date:).seat_inventory_frozen_at.present?
      end

      test "zero-total assigned checkout commits selected seat holds" do
        product, event_date, seat_ids = create_assigned_seated_ticket(amount_minor: 0)

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [],
                     seat_assignments: seat_assignments(event_date, seat_ids, quantity: 1) } ],
          key: "assigned-free-checkout-#{SecureRandom.hex(5)}"
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        item = order.order_items.sole
        assert_equal "fulfilled", order.status
        assert_equal %w[committed committed], Catalog::EventSeatReservation.where(order_item: item)
          .order(:admission_position).pluck(:status)
        assert_equal "committed", Catalog::VenueCapacityReservation.where(order_item_id: item.id).sole.status
        assert_empty Orders::Payment.where(order:)
      end

      test "checkout expiration releases selected seat holds with the other inventory" do
        product, event_date, seat_ids = create_assigned_seated_ticket
        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 2, answers: [], consents: [],
                     seat_assignments: seat_assignments(event_date, seat_ids) } ],
          key: "assigned-expired-checkout-#{SecureRandom.hex(5)}"
        )
        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        item = order.order_items.sole

        release = Orders::ReleaseCheckout.call(order:, at: order.expires_at + 1.second)

        assert_predicate release, :success?, release.error&.message
        assert_equal "expired", order.reload.status
        assert_equal 4, Catalog::EventSeatReservation.where(order_item: item, status: "released").count
        assert_equal 0, Catalog::VenueCapacityReservation.where(order_item_id: item.id).sole.event_date.reload.held_venue_count
      end

      test "mixed_ga_and_seated_dates_reserve_the_correct_pools" do
        product, seated_date, ga_date, seat_id = create_mixed_mode_seated_ticket

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [],
                     seat_assignments: [ {
                       event_date_id: seated_date.id,
                       package_unit_number: 1,
                       admission_position: 1,
                       seat_id:
                     } ] } ],
          key: "mixed-mode-seat-checkout-#{SecureRandom.hex(5)}"
        )

        assert_predicate result, :success?, error_detail(result)
        item = result.value.order.order_items.sole
        assert_equal [ seated_date.id ], Catalog::EventSeatReservation.where(order_item_id: item.id).pluck(:event_date_id)
        assert_equal [ seated_date.id, ga_date.id ].sort,
          Catalog::VenueCapacityReservation.where(order_item_id: item.id).pluck(:event_date_id).sort
        assert Events::EventDateSeatMap.find_by!(event_date: seated_date).seat_inventory_frozen_at.present?
        assert_nil Events::EventDateSeatMap.find_by(event_date: ga_date)
      end

      test "assigned_line_requires_one_seat_per_slot_and_date" do
        product, _event_date, = create_assigned_seated_ticket
        registrations_before = Ticketing::Registration.count

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 2, answers: [], consents: [], seat_assignments: [] } ],
          key: "assigned-checkout-missing-seats-#{SecureRandom.hex(5)}"
        )

        assert_predicate result, :failure?
        assert_equal "seat_selection_required", result.error.code
        assert_equal registrations_before, Ticketing::Registration.count
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "selection_replay_returns_same_holds_and_changed_seat_selection_conflicts_on_same_key" do
        product, event_date, seat_ids = create_assigned_seated_ticket
        assignments = seat_assignments(event_date, seat_ids)
        key = "assigned-checkout-replay-#{SecureRandom.hex(5)}"
        first = call_selection(
          items: [ { event_product_id: product.id, quantity: 2, answers: [], consents: [],
                     seat_assignments: assignments } ], key:
        )
        replay = call_selection(
          items: [ { event_product_id: product.id, quantity: 2, answers: [], consents: [],
                     seat_assignments: assignments } ], key:
        )
        changed = assignments.deep_dup
        changed[0][:seat_id], changed[1][:seat_id] = changed[1][:seat_id], changed[0][:seat_id]
        conflict = call_selection(
          items: [ { event_product_id: product.id, quantity: 2, answers: [], consents: [],
                     seat_assignments: changed } ], key:
        )

        assert_predicate first, :success?, error_detail(first)
        assert_predicate replay, :success?, error_detail(replay)
        assert_equal first.value.order.id, replay.value.order.id
        assert_equal 4, Catalog::EventSeatReservation.count
        assert_predicate conflict, :failure?
        assert_equal "idempotency_conflict", conflict.error.code
        assert_equal 4, Catalog::EventSeatReservation.count
      end

      test "creates one pending order for a mixed free and paid ticket selection" do
        free_product = create_ticket_product(name: "Free GA", etb_minor: 0)
        paid_product = create_ticket_product(name: "Paid VIP", etb_minor: 1_500)

        result = call_selection(
          items: [
            { event_product_id: free_product.id, quantity: 1, answers: [], consents: [] },
            { event_product_id: paid_product.id, quantity: 1, answers: [], consents: [] }
          ],
          key: "mixed-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        assert_equal "pending_payment", order.status
        assert_equal "ETB", order.charge_currency
        assert_equal 2, order.order_items.count
        assert_equal 2, order.order_items.where.not(registration_id: nil).count
        assert_equal [ 0, 1_500 ], order.order_items.order(:charge_unit_amount_minor).pluck(:charge_unit_amount_minor)
        assert_empty Ticketing::Ticket.where(order_item_id: order.order_items.select(:id))
        assert_empty Orders::Payment.where(order:)
      end

      test "pays for a gift as the buyer while reserving the registration for a separate recipient" do
        product = create_ticket_product(name: "Giftable admission", etb_minor: 1_500)
        gift_input = {
          recipient_phone: "0911000101",
          recipient_email: "  GIFT@EXAMPLE.COM ",
          note: "  Happy birthday!  "
        }

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [], gift: gift_input } ],
          key: "gift-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        item = order.order_items.sole
        gift = item.gift_purchase
        assert_predicate gift, :present?, "expected checkout to persist the explicit gift intent"
        assert_equal @buyer.id, order.buyer_user_id
        assert_equal "pending_payment", order.status
        assert_equal "gift_pending_claim", item.registration.status
        assert_equal "+251911000101", item.registration.user.phone
        assert_not_equal @buyer.id, item.registration.user_id
        assert_equal item.registration.user_id, gift.recipient_user_id
        assert_equal "+251911000101", gift.recipient_phone
        assert_equal "gift@example.com", gift.recipient_email
        assert_equal "Happy birthday!", gift.note
        assert_empty result.value.registrations
        assert_equal [ { id: gift.id, status: "pending_payment", expires_at: gift.expires_at,
                         delivery_status: "pending", line_id: nil } ], result.value.gift_purchases
        assert_empty Ticketing::Ticket.where(order_item_id: item.id)
        refute_includes result.value.gift_purchases.to_json, gift_input[:recipient_phone]
        refute_includes result.value.gift_purchases.to_json, gift_input[:note]
      end

      test "rejects repeated gift lines that exceed the shared product capacity atomically" do
        product = create_ticket_product(
          name: "Same-product gift capacity",
          etb_minor: 1_500,
          inventory_mode: "event_wide",
          capacity: 1
        )
        items = [
          { event_product_id: product.id, line_id: "c865cacc-b477-4f4b-851c-c1e64716a740",
            quantity: 1, answers: [], consents: [], gift: { recipient_phone: "0911000111" } },
          { event_product_id: product.id, line_id: "e9c02143-2de4-41b2-8f5a-c7f1eceb9df8",
            quantity: 1, answers: [], consents: [], gift: { recipient_phone: "0911000112" } }
        ]

        result = call_selection(items:, key: "batch-gift-over-capacity")

        assert_predicate result, :failure?
        assert_equal "inventory_unavailable", result.error.code
        assert_empty Orders::Order.where(event: @event)
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_equal 0, product.inventories.sole.held_count
      end

      test "does not bypass the product per-order maximum by splitting gifts into lines" do
        product = create_ticket_product(name: "Gift line order limit", etb_minor: 1_500)
        product.update!(max_per_order: 1)
        items = [
          { event_product_id: product.id, line_id: "c865cacc-b477-4f4b-851c-c1e64716a740",
            quantity: 1, answers: [], consents: [], gift: { recipient_phone: "0911000111" } },
          { event_product_id: product.id, line_id: "e9c02143-2de4-41b2-8f5a-c7f1eceb9df8",
            quantity: 1, answers: [], consents: [], gift: { recipient_phone: "0911000112" } }
        ]

        result = call_selection(items:, key: "batch-gift-over-product-limit")

        assert_predicate result, :failure?
        assert_equal "quantity_outside_product_limit", result.error.code
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "creates replayable separate gifts for the same ticket product" do
        product = create_ticket_product(name: "Batch gift offer", etb_minor: 1_500)
        product.update!(min_per_order: 2)
        promotion = Catalog::Promotion.create!(
          event: @event,
          name: "Batch gift discount",
          type: "percentage",
          percentage_basis_points: 1_000,
          currency: "ETB",
          status: "active",
          per_user_limit: 1
        )
        Catalog::PromotionCode.create!(
          promotion:,
          code: "BATCH10",
          code_digest: Catalog::PromotionCode.code_digest_for(event_id: @event.id, code: "BATCH10")
        )
        first_line_id = "c865cacc-b477-4f4b-851c-c1e64716a740"
        second_line_id = "e9c02143-2de4-41b2-8f5a-c7f1eceb9df8"
        items = [
          {
            event_product_id: product.id, line_id: first_line_id, quantity: 1,
            answers: [], consents: [], gift: { recipient_phone: "0911000111", note: "First" }
          },
          {
            event_product_id: product.id, line_id: second_line_id, quantity: 1,
            answers: [], consents: [], gift: { recipient_phone: "0911000112", note: "Second" }
          }
        ]
        key = "batch-gift-same-product-#{SecureRandom.hex(4)}"

        result = call_selection(items:, key:, promotion_code: "BATCH10")

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        order_items = order.order_items.includes(:gift_purchase, registration: :user).order(:id).to_a
        assert_equal 2, order_items.length
        assert_equal [ product.id, product.id ], order_items.map(&:event_product_id)
        assert_equal 3_000, order.subtotal_minor
        assert_equal 300, order.discount_minor
        assert_equal [ -150, -150 ], order.order_adjustments.where(type: "discount").order(:order_item_id)
          .pluck(:amount_minor)
        items_by_line_id = order_items.index_by { |item| item.gift_purchase.client_line_id }
        assert_equal [ first_line_id, second_line_id ].sort, items_by_line_id.keys.sort
        assert_equal "+251911000111", items_by_line_id.fetch(first_line_id).registration.user.phone
        assert_equal "+251911000112", items_by_line_id.fetch(second_line_id).registration.user.phone
        assert_equal "First", items_by_line_id.fetch(first_line_id).gift_purchase.note
        assert_equal "Second", items_by_line_id.fetch(second_line_id).gift_purchase.note
        assert_equal [ first_line_id, second_line_id ].sort,
          result.value.gift_purchases.map { |gift| gift.fetch(:line_id) }.sort

        counts = [ Orders::Order.count, Orders::OrderItem.count, Orders::GiftPurchase.count,
                   Ticketing::Registration.count ]
        replay = call_selection(items:, key:, promotion_code: "BATCH10")

        assert_predicate replay, :success?, error_detail(replay)
        assert_equal order.id, replay.value.order.id
        assert_equal result.value.gift_purchases.sort_by { |gift| gift.fetch(:line_id) },
          replay.value.gift_purchases.sort_by { |gift| gift.fetch(:line_id) }
        assert_equal counts, [ Orders::Order.count, Orders::OrderItem.count, Orders::GiftPurchase.count,
                               Ticketing::Registration.count ]

        changed_items = items.deep_dup
        changed_items.first[:line_id] = "aabccacc-b477-4f4b-851c-c1e64716a740"
        conflict = call_selection(items: changed_items, key:, promotion_code: "BATCH10")

        assert_predicate conflict, :failure?
        assert_equal "idempotency_conflict", conflict.error.code
        assert_equal counts, [ Orders::Order.count, Orders::OrderItem.count, Orders::GiftPurchase.count,
                               Ticketing::Registration.count ]
      end

      test "does not bypass a recipient's package purchase limit with a gift" do
        product = create_ticket_product(
          name: "Recipient limit gift",
          etb_minor: 1_500,
          max_packages_per_user: 1
        )
        recipient_identity = Core::PhoneIdentity::ResolveOrCreate.call(
          phone: "0911000106",
          actor: nil,
          allow_actor_mismatch: true
        ).value
        prior_registration = Ticketing::Registration.create!(
          event: @event,
          ticket_type: product.ticket_type,
          user: recipient_identity.user,
          created_by: @buyer,
          source: "self_service",
          identity_digest: recipient_identity.digest,
          package_quantity: 1,
          admissions_per_unit_snapshot: 1,
          party_size: 1,
          status: "cancelled",
          submitted_at: @quoted_at
        )
        reservation = Ticketing::PurchaseLimits::Reserve.call(
          registration: prior_registration,
          user: recipient_identity.user,
          quantity: 1,
          expires_at: @quoted_at + 10.minutes,
          idempotency_key: "prior-recipient-gift-limit"
        )
        assert_predicate reservation, :success?, reservation.error&.message
        committed = Ticketing::PurchaseLimits::Commit.call(
          registration: prior_registration,
          user: recipient_identity.user,
          idempotency_key: "commit-prior-recipient-gift-limit"
        )
        assert_predicate committed, :success?, committed.error&.message

        result = call_selection(
          items: [ {
            event_product_id: product.id,
            quantity: 1,
            answers: [],
            consents: [],
            gift: { recipient_phone: "0911000106" }
          } ],
          key: "recipient-limit-gift-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :failure?
        assert_equal "purchase_limit_exceeded", result.error.code
        assert_equal 1, Ticketing::Registration.where(ticket_type: product.ticket_type).count
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
        assert_empty Orders::GiftPurchase.all
      end

      test "fulfills a zero-total gift order without confirming or issuing to the payer" do
        product = create_ticket_product(name: "Free gift admission", etb_minor: 0)

        result = call_selection(
          items: [ {
            event_product_id: product.id,
            quantity: 1,
            answers: [],
            consents: [],
            gift: { recipient_phone: "0911000102", note: "A free gift" }
          } ],
          key: "free-gift-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        item = order.order_items.sole
        assert_equal "fulfilled", order.status
        assert_equal "gift_pending_claim", item.registration.status
        assert_equal "ready", item.gift_purchase.status
        assert_equal "gift_claim_pending", result.value.next_action
        assert_empty result.value.registrations
        assert_empty Ticketing::Ticket.where(order_item_id: item.id)
        event = Core::OutboxEvent.find_by!(aggregate: order, event_type: "orders.payment.fulfilled")
        assert_equal [ item.id ], event.payload.fetch("gift_order_item_ids")
        ready_event = Core::OutboxEvent.find_by!(aggregate: item.gift_purchase, event_type: "orders.gift_purchase.ready")
        assert_equal item.gift_purchase.id, ready_event.payload.fetch("gift_purchase_id")
        assert_equal 0, Orders::Payment.where(order:).count

        issued = Ticketing::OutboxHandlers::OrderFulfilled.call(event:)

        assert_predicate issued, :success?, issued.error&.message
        assert_empty Ticketing::Ticket.where(order_item_id: item.id)
      end

      test "replaying checkout while a gift awaits recipient consent keeps the gift claim action" do
        product = create_ticket_product(name: "Gift consent replay", etb_minor: 0)
        key = "gift-consent-replay-#{SecureRandom.hex(6)}"
        items = [ {
          event_product_id: product.id,
          quantity: 1,
          answers: [],
          consents: [],
          gift: { recipient_phone: "0911000107" }
        } ]
        created = call_selection(items:, key:)
        assert_predicate created, :success?, error_detail(created)

        gift = created.value.order.order_items.sole.gift_purchase
        _document, version = create_consent_document(scope: "admission_slot", required: true)

        claim = Orders::GiftPurchases::Claim.call(
          gift_purchase_id: gift.id,
          token: gift.token,
          actor: nil,
          submission: Ticketing::RegistrationSubmission.new(
            package_quantity: 1, selected_event_date_id: nil, answers: [], consents: []
          ),
          idempotency_key: "gift-claim-pending-consent-#{SecureRandom.hex(6)}"
        )

        assert_predicate claim, :success?, claim.error&.message
        assert_equal "pending_recipient_consent", claim.value.gift_purchase.status
        assert_equal version.id, gift.order_item.registration.consent_requirements.sole.consent_document_version_id

        replay = call_selection(items:, key:)

        assert_predicate replay, :success?, error_detail(replay)
        assert_equal "gift_claim_pending", replay.value.next_action
      end

      test "reusing a selection key with a different gift recipient or note conflicts" do
        product = create_ticket_product(name: "Gift replay admission", etb_minor: 1_500)
        key = "gift-replay-#{SecureRandom.hex(6)}"
        first_items = [ {
          event_product_id: product.id, quantity: 1, answers: [], consents: [],
          gift: { recipient_phone: "0911000103", note: "First note" }
        } ]
        first = call_selection(items: first_items, key:)
        changed_items = first_items.deep_dup
        changed_items.sole[:gift][:note] = "Changed note"

        conflict = call_selection(items: changed_items, key:)

        assert_predicate first, :success?, error_detail(first)
        assert_predicate conflict, :failure?
        assert_equal "idempotency_conflict", conflict.error.code
        assert_equal 1, Orders::Order.where(event: @event, buyer_user: @buyer).count
        assert_equal 1, Orders::GiftPurchase.count
      end

      test "keeps self-purchase registrations and gift registrations separate in one basket" do
        self_product = create_ticket_product(name: "Self and gift ticket", etb_minor: 1_000)
        gift_product = create_ticket_product(name: "Gift and self ticket", etb_minor: 1_200)

        result = call_selection(
          items: [
            { event_product_id: self_product.id, quantity: 1, answers: [], consents: [] },
            { event_product_id: gift_product.id, quantity: 1, answers: [], consents: [],
              gift: { recipient_phone: "0911000104", note: "Mixed gift" } }
          ],
          key: "mixed-self-gift-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        items = result.value.order.order_items.includes(:registration, :gift_purchase).index_by(&:event_product_id)
        assert_equal @buyer.id, items.fetch(self_product.id).registration.user_id
        assert_not_equal @buyer.id, items.fetch(gift_product.id).registration.user_id
        assert_equal [ items.fetch(self_product.id).registration.id ], result.value.registrations.map(&:id)
        assert_equal [ items.fetch(gift_product.id).gift_purchase.id ], result.value.gift_purchases.map { |gift| gift.fetch(:id) }
      end

      test "creates one order for ticket and merchandise with a ticket registration only" do
        ticket = create_ticket_product(name: "Mixed basket ticket", etb_minor: 1_000)
        merchandise = create_add_on_product(
          name: "Mixed basket shirt", type: "merchandise", amount_minor: 250,
          inventory_mode: "event_wide", capacity: 10
        )

        result = call_selection(items: [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: merchandise.id, quantity: 2 }
        ], key: "ticket-merch-#{SecureRandom.hex(6)}")

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        items = order.order_items.includes(:registration).index_by(&:event_product_id)
        assert_equal 1_500, order.total_minor
        assert_equal 2, items.size
        assert_equal ticket.id, items.fetch(ticket.id).event_product_id
        assert_predicate items.fetch(ticket.id).registration, :present?
        assert_nil items.fetch(merchandise.id).registration
        assert_equal [ items.fetch(ticket.id).registration.id ], result.value.registrations.map(&:id)
        assert_equal 1, Catalog::InventoryReservation.where(order_item_id: items.fetch(merchandise.id).id).count
        assert_empty Orders::Payment.where(order:)
      end

      test "creates one order for ticket and date-scoped parking" do
        second_date = @event.event_dates.create!(
          name: "Second parking date #{SecureRandom.hex(3)}",
          starts_at: @quoted_at + 2.days,
          ends_at: @quoted_at + 2.days + 2.hours,
          status: "scheduled"
        )
        ticket = create_ticket_product(name: "Parking bundle ticket", etb_minor: 1_000)
        parking = create_add_on_product(
          name: "Weekend parking", type: "parking", amount_minor: 200,
          inventory_mode: "per_date", inventory_dates: [ @event_date, second_date ],
          access_dates: [ @event_date, second_date ], access_type: "parking", capacity: 10
        )
        items = [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: parking.id, quantity: 1, event_date_ids: [ @event_date.id ] }
        ]
        key = "ticket-parking-#{SecureRandom.hex(6)}"

        result = call_selection(items:, key:)

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        parking_item = order.order_items.find_by!(event_product_id: parking.id)
        assert_nil parking_item.registration_id
        reservation = Catalog::InventoryReservation.includes(:product_inventory)
          .find_by!(order_item_id: parking_item.id)
        assert_equal @event_date.id.to_s, reservation.product_inventory.event_date_id.to_s

        replay = call_selection(items:, key:)
        assert_predicate replay, :success?, error_detail(replay)
        assert_equal order.id, replay.value.order.id
        assert_equal 2, order.order_items.count

        changed_dates = items.deep_dup
        changed_dates.last[:event_date_ids] = [ second_date.id ]
        conflict = call_selection(items: changed_dates, key:)
        assert_predicate conflict, :failure?
        assert_equal "idempotency_conflict", conflict.error.code
      end

      test "pairs interleaved ticket lines to registrations by product" do
        first_ticket = create_ticket_product(name: "Interleaved ticket one", etb_minor: 500)
        merchandise = create_add_on_product(
          name: "Interleaved merchandise", type: "merchandise", amount_minor: 100,
          inventory_mode: "event_wide", capacity: 5
        )
        second_ticket = create_ticket_product(name: "Interleaved ticket two", etb_minor: 700)
        items = [
          admission_item(first_ticket),
          admission_item(merchandise),
          admission_item(second_ticket)
        ]

        result = call_selection(items:, key: "interleaved-#{SecureRandom.hex(6)}")

        assert_predicate result, :success?, error_detail(result)
        order_items = result.value.order.order_items.includes(registration: :ticket_type).index_by(&:event_product_id)
        assert_equal first_ticket.id, order_items.fetch(first_ticket.id).registration.ticket_type.event_product_id
        assert_nil order_items.fetch(merchandise.id).registration
        assert_equal second_ticket.id, order_items.fetch(second_ticket.id).registration.ticket_type.event_product_id
        assert_equal 2, result.value.registrations.size
      end

      test "does not count noncredential add-ons as pending issuance" do
        ticket = create_ticket_product(name: "Issuance count ticket", etb_minor: 0)
        merchandise = create_add_on_product(
          name: "Two shirts", type: "merchandise", amount_minor: 0,
          inventory_mode: "event_wide", capacity: 5
        )
        items = [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: merchandise.id, quantity: 2 }
        ]
        key = "credential-count-#{SecureRandom.hex(6)}"

        result = call_selection(items:, key:)

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        assert_equal "issuing", result.value.next_action
        outbox = Core::OutboxEvent.find_by!(aggregate: order, event_type: "orders.payment.fulfilled")
        dispatch = Core::Outbox::Dispatch.call(event_id: outbox.id)
        assert_predicate dispatch, :success?, dispatch.error&.message

        replay = call_selection(items:, key:)
        assert_predicate replay, :success?, error_detail(replay)
        assert_equal "confirmed", replay.value.next_action
      end

      test "replays legacy ticket-only receipts after adding empty add-on dates" do
        ticket = create_ticket_product(name: "Legacy replay ticket", etb_minor: 1_000)
        items = [ { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] } ]
        key = "legacy-selection-replay-#{SecureRandom.hex(6)}"
        result = call_selection(items:, key:)
        assert_predicate result, :success?, error_detail(result)
        audit = Core::AuditLog.find_by!(
          action: "orders.admission_selection.created",
          auditable_type: "Orders::Order",
          auditable_id: result.value.order.id
        )
        command = Orders::AdmissionSelections::Create.new(
          event: @event, buyer: @buyer, idempotency_key: key,
          selection: { items:, charge_currency: "ETB", quoted_at: @quoted_at }
        )
        legacy_items = Orders::AdmissionSelectionEnvelope.new(items:).items.map do |item|
          item.to_h.except(:event_date_ids)
        end
        legacy_payload = {
          event_id: @event.id,
          buyer_id: @buyer.id,
          charge_currency: "ETB",
          promotion_id: nil,
          promotion_code: "",
          guest_identity: { guest: false },
          items: legacy_items
        }
        legacy_digest = Core::KeyedDigest.digest(
          namespace: "orders-admission-selection-request:#{@event.id}",
          value: ActiveSupport::JSON.encode(command.send(:canonical, legacy_payload))
        )
        command.send(:prepare_request!)
        command.send(:resolve_promotion!)
        actual_payload = {
          event_id: @event.id,
          buyer_id: @buyer.id,
          charge_currency: command.send(:charge_currency),
          promotion_id: command.instance_variable_get(:@promotion)&.id,
          promotion_code: command.send(:promotion_code),
          guest_identity: command.send(:guest_identity_digest),
          items: command.send(:digest_items)
        }
        assert_equal legacy_payload, actual_payload
        assert_equal legacy_digest, command.send(:request_digest)
        audit.update!(metadata: audit.metadata.to_h.merge("request_digest" => legacy_digest))

        replay = call_selection(items:, key:)

        assert_predicate replay, :success?, error_detail(replay)
        assert_equal result.value.order.id, replay.value.order.id
      end

      test "rejects add-on-only admission selections" do
        merchandise = create_add_on_product(
          name: "Standalone shirt", type: "merchandise", amount_minor: 250,
          inventory_mode: "event_wide", capacity: 5
        )
        order_count = Orders::Order.count
        registration_count = Ticketing::Registration.count

        result = call_selection(
          items: [ { event_product_id: merchandise.id, quantity: 1 } ],
          key: "addon-only-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :failure?
        assert_equal "admission_selection_invalid", result.error.code
        assert_equal order_count, Orders::Order.count
        assert_equal registration_count, Ticketing::Registration.count
      end

      test "rejects unsupported other products" do
        ticket = create_ticket_product(name: "Supported ticket", etb_minor: 500)
        other = create_add_on_product(
          name: "Unsupported other", type: "other", amount_minor: 100,
          inventory_mode: "event_wide", capacity: 5
        )
        order_count = Orders::Order.count

        result = call_selection(items: [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: other.id, quantity: 1 }
        ], key: "unsupported-addon-#{SecureRandom.hex(6)}")

        assert_predicate result, :failure?
        assert_equal "product_unavailable", result.error.code
        assert_equal order_count, Orders::Order.count
      end

      test "rejects ticket-only fields on an add-on without partial writes" do
        ticket = create_ticket_product(name: "Ticket-only fields admission", etb_minor: 500)
        merchandise = create_add_on_product(
          name: "Ticket-only fields shirt", type: "merchandise", amount_minor: 100,
          inventory_mode: "event_wide", capacity: 5
        )
        registration_count = Ticketing::Registration.count
        order_count = Orders::Order.count

        result = call_selection(items: [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          {
            event_product_id: merchandise.id,
            quantity: 1,
            registration_id: SecureRandom.uuid,
            answers: [ { question_key: "name", value: "Ada" } ],
            consents: [ { request_uuid: SecureRandom.uuid } ],
            audience_proof: { access_code: "NOT-AN-ADD-ON-PROOF" }
          }
        ], key: "addon-ticket-fields-#{SecureRandom.hex(6)}")

        assert_predicate result, :failure?
        assert_equal "admission_selection_invalid", result.error.code
        assert_equal registration_count, Ticketing::Registration.count
        assert_equal order_count, Orders::Order.count
      end

      test "rejects add-on date ids on a ticket line" do
        ticket = create_ticket_product(name: "Ticket date contract", etb_minor: 500)
        registration_count = Ticketing::Registration.count
        order_count = Orders::Order.count

        result = call_selection(items: [ {
          event_product_id: ticket.id,
          quantity: 1,
          event_date_ids: [ @event_date.id ],
          answers: [],
          consents: []
        } ], key: "ticket-date-contract-#{SecureRandom.hex(6)}")

        assert_predicate result, :failure?
        assert_equal "admission_selection_invalid", result.error.code
        assert_equal registration_count, Ticketing::Registration.count
        assert_equal order_count, Orders::Order.count
      end

      test "rejects a manual ticket mixed with an add-on atomically" do
        ticket = create_ticket_product(
          name: "Manual ticket", etb_minor: 1_000, approval_mode: "manual"
        )
        merchandise = create_add_on_product(
          name: "Manual basket shirt", type: "merchandise", amount_minor: 100,
          inventory_mode: "event_wide", capacity: 5
        )
        registration_count = Ticketing::Registration.count
        order_count = Orders::Order.count

        result = call_selection(items: [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: merchandise.id, quantity: 1 }
        ], key: "manual-addon-#{SecureRandom.hex(6)}")

        assert_predicate result, :failure?
        assert_equal "admission_selection_manual_approval_mixed", result.error.code
        assert_equal registration_count, Ticketing::Registration.count
        assert_equal order_count, Orders::Order.count
      end

      test "does not create an add-on order or hold when a ticket enters the waitlist path" do
        ticket = create_ticket_product(
          name: "Sold out waitlist ticket", etb_minor: 1_000,
          inventory_mode: "event_wide", capacity: 1, waitlist_enabled: true
        )
        ticket.inventories.find_by!(event_date_id: nil).update!(sold_count: 1)
        merchandise = create_add_on_product(
          name: "Waitlist basket shirt", type: "merchandise", amount_minor: 100,
          inventory_mode: "event_wide", capacity: 5
        )
        order_count = Orders::Order.count

        result = call_selection(items: [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: merchandise.id, quantity: 1 }
        ], key: "waitlist-addon-#{SecureRandom.hex(6)}")

        assert_predicate result, :success?, error_detail(result)
        assert_equal "waitlist_available", result.value.next_action
        assert_equal [ ticket.id.to_s ], result.value.waitlist_product_ids
        assert_equal order_count, Orders::Order.count
        assert_equal 0, merchandise.inventories.sole.held_count
      end

      test "rolls back ticket registration when an add-on cannot be quoted" do
        ticket = create_ticket_product(name: "Rollback ticket", etb_minor: 1_000)
        unpriced_merchandise = create_add_on_product(
          name: "Unpriced shirt", type: "merchandise", amount_minor: nil,
          inventory_mode: "event_wide", capacity: 5
        )
        registration_count = Ticketing::Registration.count
        order_count = Orders::Order.count

        result = call_selection(items: [
          { event_product_id: ticket.id, quantity: 1, answers: [], consents: [] },
          { event_product_id: unpriced_merchandise.id, quantity: 1 }
        ], key: "rollback-addon-#{SecureRandom.hex(6)}")

        assert_predicate result, :failure?
        assert_equal "unsupported_currency", result.error.code
        assert_equal registration_count, Ticketing::Registration.count
        assert_equal order_count, Orders::Order.count
      end

      test "fulfills a zero-total selection without starting a provider payment" do
        free_product = create_ticket_product(
          name: "Currency-specific free admission",
          etb_minor: 0,
          usd_minor: 1_500
        )
        key = "zero-total-admission-#{SecureRandom.hex(6)}"

        result = call_selection(
          items: [ { event_product_id: free_product.id, quantity: 1, answers: [], consents: [] } ],
          currency: "ETB",
          key:
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        assert_equal "fulfilled", order.status
        assert_equal 0, order.total_minor
        assert_equal 0, Orders::Payment.where(order:).count
        assert_equal [ "confirmed" ], result.value.registrations.map(&:status)
        assert_equal [ "confirmed" ], Ticketing::Registration
          .where(id: result.value.registrations.map(&:id))
          .pluck(:status)
        registration = result.value.registrations.sole
        confirmation_audits = Core::AuditLog.where(
          action: "ticketing.registration.free_order_confirmed",
          auditable_type: "Ticketing::Registration",
          auditable_id: registration.id
        )
        assert_equal 1, confirmation_audits.count
        assert_equal [ "pending_payment", "confirmed" ], confirmation_audits.sole.audited_changes.fetch("status")
        assert_empty Core::OutboxEvent.where(
          aggregate_type: "Ticketing::Registration",
          aggregate_id: registration.id,
          event_type: "ticketing.registration.issuance_ready"
        )
        outbox = Core::OutboxEvent.find_by!(aggregate: order, event_type: "orders.payment.fulfilled")
        assert_equal "issuing", result.value.next_action

        replay_before_issuance = call_selection(
          items: [ { event_product_id: free_product.id, quantity: 1, answers: [], consents: [] } ],
          currency: "ETB",
          key:
        )
        assert_predicate replay_before_issuance, :success?, error_detail(replay_before_issuance)
        assert_equal "issuing", replay_before_issuance.value.next_action
        assert_equal [ "confirmed" ], replay_before_issuance.value.registrations.map(&:status)
        assert_equal 1, confirmation_audits.count

        dispatch = Core::Outbox::Dispatch.call(event_id: outbox.id)

        assert_predicate dispatch, :success?, dispatch.error&.message
        assert_equal 1, Ticketing::Ticket.where(order_item_id: order.order_items.select(:id)).count
        replay = call_selection(
          items: [ { event_product_id: free_product.id, quantity: 1, answers: [], consents: [] } ],
          currency: "ETB",
          key:
        )
        assert_predicate replay, :success?, error_detail(replay)
        assert_equal "confirmed", replay.value.next_action
      end

      test "free stream ticket does not consume physical venue capacity" do
        @event_date.update!(venue_capacity: 0)
        product = create_ticket_product(
          name: "Stream only admission", etb_minor: 0, access_type: "stream", date_selection: "choose_one"
        )

        result = call_selection(
          items: [ {
            event_product_id: product.id, quantity: 1, selected_event_date_id: @event_date.id,
            answers: [], consents: []
          } ],
          key: "stream-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal "fulfilled", result.value.order.status
        assert_empty Catalog::VenueCapacityReservation.where(
          reservation_group_id: result.value.order.order_items.select(:id)
        )
        assert_equal 0, @event_date.reload.held_venue_count
        assert_equal 0, @event_date.issued_venue_count
      end

      test "confirms every registration in a zero-total multi-product selection" do
        products = [
          create_ticket_product(name: "Free GA #{SecureRandom.hex(3)}", etb_minor: 0),
          create_ticket_product(name: "Free VIP #{SecureRandom.hex(3)}", etb_minor: 0)
        ]
        items = products.map do |product|
          { event_product_id: product.id, quantity: 1, answers: [], consents: [] }
        end

        result = call_selection(items:, key: "zero-total-basket-#{SecureRandom.hex(5)}")

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        assert_equal 0, order.total_minor
        assert_equal "fulfilled", order.reload.status
        assert_equal 2, result.value.registrations.size
        assert_equal [ "confirmed", "confirmed" ], result.value.registrations.map(&:status).sort
        assert_equal 2, Ticketing::Registration.where(id: result.value.registrations.map(&:id), status: "confirmed").count

        outbox = Core::OutboxEvent.find_by!(aggregate: order, event_type: "orders.payment.fulfilled")
        dispatch = Core::Outbox::Dispatch.call(event_id: outbox.id)

        assert_predicate dispatch, :success?, dispatch.error&.message
        assert_equal 2, Ticketing::Ticket.where(order_item_id: order.order_items.select(:id)).count
      end

      test "a valid promotion that reduces the final total to zero uses no-provider fulfillment" do
        product = create_ticket_product(name: "Promotion-free admission", etb_minor: 1_500)
        promotion = Catalog::Promotion.create!(
          event: @event,
          name: "Comped admission",
          type: "percentage",
          percentage_basis_points: 10_000,
          currency: "ETB",
          status: "active",
          per_user_limit: 1
        )
        code = "COMPED100"
        Catalog::PromotionCode.create!(
          promotion:,
          code:,
          code_digest: Catalog::PromotionCode.code_digest_for(event_id: @event.id, code:)
        )

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
          key: "admission-promotion-zero-#{SecureRandom.hex(4)}",
          promotion_code: code
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        assert_equal 0, order.total_minor
        assert_equal 1_500, order.discount_minor
        assert_equal "fulfilled", order.status
        assert_empty Orders::Payment.where(order:)
        assert_equal "issuing", result.value.next_action
      end

      test "uses the paid override when the buyer selects its currency" do
        product = create_ticket_product(
          name: "Currency-specific paid admission",
          etb_minor: 0,
          usd_minor: 1_500
        )
        Catalog::ExchangeRate.create!(
          from_currency: "ETB",
          to_currency: "USD",
          rate: BigDecimal("0.1"),
          effective_from: @quoted_at - 1.day
        )

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
          currency: "USD",
          key: "paid-override-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        order = result.value.order
        assert_equal "pending_payment", order.status
        assert_equal "USD", order.charge_currency
        assert_equal 1_500, order.order_items.sole.charge_unit_amount_minor
      end

      test "replays the original order for the same key and conflicts on changed selection" do
        free_product = create_ticket_product(name: "Replay free", etb_minor: 0)
        key = "admission-selection-replay-#{SecureRandom.hex(6)}"
        items = [ { event_product_id: free_product.id, quantity: 1, answers: [], consents: [] } ]

        assert_idempotent(-> { call_selection(items:, key:) }, counter: -> { Orders::Order.count })
        first = call_selection(items:, key:)
        replay = call_selection(items:, key:)
        conflict = call_selection(
          items: [ { event_product_id: free_product.id, quantity: 2, answers: [], consents: [] } ],
          key:
        )

        assert_predicate first, :success?, first.error&.message
        assert_predicate replay, :success?, replay.error&.message
        assert_equal first.value.order.id, replay.value.order.id
        assert_predicate conflict, :failure?
        assert_equal "idempotency_conflict", conflict.error.code
        assert_equal 1, Orders::Order.where(buyer_user: @buyer, event: @event).count
      end

      test "guest order replay binds the idempotency key to guest contact inputs" do
        product = create_ticket_product(name: "Guest replay admission", etb_minor: 1_500)
        phone = "+251911#{SecureRandom.random_number(1_000_000).to_s.rjust(6, "0")}"
        key = "guest-admission-replay-#{SecureRandom.hex(4)}"
        request = lambda do |full_name: "Guest Buyer", phone_confirmation: true|
          Orders::AdmissionSelections::Create.call(
            event: @event,
            buyer: nil,
            idempotency_key: key,
            selection: {
              items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
              charge_currency: "ETB",
              guest: true,
              phone:,
              phone_confirmation:,
              full_name:,
              quoted_at: @quoted_at
            }
          )
        end

        first = request.call
        replay = request.call
        conflict = request.call(full_name: "Different Guest")
        confirmation_conflict = request.call(phone_confirmation: false)

        assert_predicate first, :success?, error_detail(first)
        assert_predicate replay, :success?, error_detail(replay)
        assert_equal first.value.order.id, replay.value.order.id
        assert_predicate replay.value.guest_order_token, :present?
        assert_equal "idempotency_conflict", conflict.error.code
        assert_equal "idempotency_conflict", confirmation_conflict.error.code
        assert_equal 1, Orders::Order.where(event: @event, buyer_user: first.value.order.buyer_user).count
      end

      test "resolves and applies a promotion code to an admission selection" do
        product = create_ticket_product(name: "Discounted admission", etb_minor: 1_500)
        promotion = Catalog::Promotion.create!(
          event: @event,
          name: "Admission discount",
          type: "percentage",
          percentage_basis_points: 1_000,
          currency: "ETB",
          status: "active",
          per_user_limit: 1
        )
        code = "ADMISSION10"
        Catalog::PromotionCode.create!(
          promotion:,
          code:,
          code_digest: Catalog::PromotionCode.code_digest_for(event_id: @event.id, code:)
        )

        result = Orders::AdmissionSelections::Create.call(
          event: @event,
          buyer: @buyer,
          idempotency_key: "admission-promotion-#{SecureRandom.hex(4)}",
          selection: {
            items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
            charge_currency: "ETB",
            promotion_code: " admission10 ",
            quoted_at: @quoted_at
          }
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal 150, result.value.order.discount_minor
        assert_equal promotion.id, result.value.order.promotion_redemption.promotion_id
      end

      test "rejects an invalid promotion code without creating registrations or orders" do
        product = create_ticket_product(name: "Admission invalid promotion", etb_minor: 1_500)

        result = Orders::AdmissionSelections::Create.call(
          event: @event,
          buyer: @buyer,
          idempotency_key: "admission-invalid-promotion-#{SecureRandom.hex(4)}",
          selection: {
            items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
            charge_currency: "ETB",
            promotion_code: "NOT-A-REAL-CODE",
            quoted_at: @quoted_at
          }
        )

        assert_predicate result, :failure?
        assert_equal "invalid_promotion_code", result.error.code
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "submits a manual offer for approval without creating an order" do
        product = create_ticket_product(name: "Reviewed admission", etb_minor: 1_500, approval_mode: "manual")

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
          key: "manual-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal "awaiting_approval", result.value.next_action
        assert_equal "pending_approval", result.value.registration.status
        assert_nil result.value.order
        assert_empty Orders::Order.where(buyer_user: @buyer, event: @event)
      end

      test "creates a zero-total order from an approved manual registration" do
        product = create_ticket_product(
          name: "Approved free admission", etb_minor: 0, approval_mode: "manual"
        )
        request = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
          key: "manual-free-request-#{SecureRandom.hex(6)}"
        )
        assert_predicate request, :success?, error_detail(request)
        assert_equal "awaiting_approval", request.value.next_action

        approved = Ticketing::RegistrationDecisions::Approve.call(
          registration: request.value.registration,
          actor: @actor,
          idempotency_key: "manual-free-approve-#{SecureRandom.hex(6)}"
        )
        assert_predicate approved, :success?, approved.error&.message

        checkout = call_selection(
          items: [ {
            event_product_id: product.id,
            registration_id: approved.value.id,
            quantity: 1,
            answers: [],
            consents: []
          } ],
          key: "manual-free-checkout-#{SecureRandom.hex(6)}"
        )

        assert_predicate checkout, :success?, error_detail(checkout)
        assert_equal "fulfilled", checkout.value.order.status
        assert_equal 0, checkout.value.order.total_minor
        assert_equal "issuing", checkout.value.next_action
        assert_equal 0, Orders::Payment.where(order: checkout.value.order).count
      end

      test "transfers the active waitlist offer hold into the checkout reservation" do
        product = create_ticket_product(
          name: "Waitlist checkout admission",
          etb_minor: 1_500,
          inventory_mode: "event_wide",
          capacity: 1,
          waitlist_enabled: true,
          max_packages_per_user: 1
        )
        submitted = Ticketing::Registrations::Submit.call(
          ticket_type: product.ticket_type,
          actor: @buyer,
          phone: @buyer.phone,
          submission: Ticketing::RegistrationSubmission.new(
            package_quantity: 1, selected_event_date_id: nil, answers: [], consents: []
          ),
          audience_proof: {},
          idempotency_key: "waitlist-checkout-register-#{SecureRandom.hex(4)}"
        )
        assert_predicate submitted, :success?, submitted.error&.message
        registration = submitted.value.registration
        queued = Ticketing::Waitlist::Enqueue.call(
          registration:, actor: @buyer, idempotency_key: "waitlist-checkout-enqueue-#{SecureRandom.hex(4)}"
        )
        assert_predicate queued, :success?, queued.error&.message
        offered = Ticketing::Waitlist::OfferNext.call(
          ticket_type: product.ticket_type,
          idempotency_key: "waitlist-checkout-offer-#{SecureRandom.hex(4)}"
        )
        assert_predicate offered, :success?, offered.error&.message
        assert_equal "offered", registration.reload.status
        assert_equal 1, product.inventories.find_by!(event_date_id: nil).reload.held_count

        result = call_selection(
          items: [ {
            event_product_id: product.id,
            registration_id: registration.id,
            quantity: 1,
            answers: [],
            consents: []
          } ],
          key: "waitlist-checkout-selection-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal "pending_payment", registration.reload.status
        assert_equal 1, product.inventories.find_by!(event_date_id: nil).reload.held_count
        assert_equal 1, result.value.order.order_items.count
        assert_equal "released", Catalog::InventoryReservation.find_by!(registration_id: registration.id).status
        assert_equal 1, Catalog::InventoryReservation.by_group(result.value.order.order_items.sole.id)
          .where(status: "held").count
        allocation = Ticketing::PurchaseLimitAllocation.find_by!(registration_id: registration.id)
        assert_equal "reserved", allocation.status
        assert_equal result.value.order.expires_at, allocation.expires_at
      end

      test "rejects a manual offer mixed with automatic tickets atomically" do
        manual_product = create_ticket_product(
          name: "Reviewed admission", etb_minor: 1_500, approval_mode: "manual"
        )
        automatic_product = create_ticket_product(name: "Public admission", etb_minor: 0)

        result = call_selection(
          items: [
            { event_product_id: manual_product.id, quantity: 1, answers: [], consents: [] },
            { event_product_id: automatic_product.id, quantity: 1, answers: [], consents: [] }
          ],
          key: "mixed-manual-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :failure?
        assert_equal "admission_selection_manual_approval_mixed", result.error.code
        assert_empty Ticketing::Registration.where(event: @event, user: @buyer)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "rejects duplicate product lines before any registration is created" do
        product = create_ticket_product(name: "Duplicate admission", etb_minor: 1_500)
        item = { event_product_id: product.id, quantity: 1, answers: [], consents: [] }

        result = call_selection(
          items: [ item, item ],
          key: "duplicate-admission-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :failure?
        assert_equal "duplicate_product", result.error.code
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "rejects non-positive quantity before any registration is created" do
        product = create_ticket_product(name: "Invalid quantity admission", etb_minor: 1_500)

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 0, answers: [], consents: [] } ],
          key: "invalid-admission-quantity-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :failure?
        assert_equal "quantity_invalid", result.error.code
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "rejects gift intent on a non-ticket product without partial writes" do
        merchandise = create_add_on_product(
          name: "Gifted merchandise is not a ticket",
          type: "merchandise",
          amount_minor: 500,
          inventory_mode: "event_wide",
          capacity: 5
        )

        result = call_selection(
          items: [ {
            event_product_id: merchandise.id,
            quantity: 1,
            gift: { recipient_phone: "0911000105", note: "This must not be a gift ticket" }
          } ],
          key: "non-ticket-gift-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :failure?
        assert_equal "admission_selection_invalid", result.error.code
        assert_nil Core::User.find_by(phone: "+251911000105")
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "returns waitlist availability before registration or proof consumption when sold out" do
        product = create_ticket_product(
          name: "Sold-out selectable ticket",
          etb_minor: 1_500,
          audience: "access_code",
          inventory_mode: "event_wide",
          capacity: 1,
          waitlist_enabled: true
        )
        inventory = product.inventories.find_by!(event_date_id: nil)
        inventory.update!(sold_count: 1)
        raw_code = "SOLD-OUT-#{SecureRandom.hex(4)}"
        code = create_access_code(product.ticket_type, raw_code)

        result = call_selection(
          items: [ {
            event_product_id: product.id,
            quantity: 1,
            answers: [],
            consents: [],
            audience_proof: { access_code: raw_code }
          } ],
          key: "sold-out-selection-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal "waitlist_available", result.value.next_action
        assert_equal [ product.id.to_s ], result.value.waitlist_product_ids
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
        assert_equal 0, code.reload.used_count
        assert_equal 0, inventory.reload.held_count
      end

      test "checks a mixed sold-out selection without writing temporary reservations" do
        available_product = create_ticket_product(
          name: "Available line beside sold-out offer",
          etb_minor: 1_000,
          inventory_mode: "event_wide",
          capacity: 1,
          waitlist_enabled: true
        )
        sold_out_product = create_ticket_product(
          name: "Sold-out line beside available offer",
          etb_minor: 1_500,
          inventory_mode: "event_wide",
          capacity: 1,
          waitlist_enabled: true
        )
        sold_out_product.inventories.find_by!(event_date_id: nil).update!(sold_count: 1)
        inventory_reservations_before = Catalog::InventoryReservation.count
        venue_reservations_before = Catalog::VenueCapacityReservation.count

        result = call_selection(
          items: [
            { event_product_id: available_product.id, quantity: 1, answers: [], consents: [] },
            { event_product_id: sold_out_product.id, quantity: 1, answers: [], consents: [] }
          ],
          key: "mixed-sold-out-selection-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal "waitlist_available", result.value.next_action
        assert_equal [ sold_out_product.id.to_s ], result.value.waitlist_product_ids
        assert_equal inventory_reservations_before, Catalog::InventoryReservation.count
        assert_equal venue_reservations_before, Catalog::VenueCapacityReservation.count
        assert_equal 0, available_product.inventories.find_by!(event_date_id: nil).reload.held_count
        assert_equal 0, sold_out_product.inventories.find_by!(event_date_id: nil).reload.held_count
        assert_empty Ticketing::Registration.where(ticket_type: [ available_product.ticket_type, sold_out_product.ticket_type ])
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "aggregates shared venue capacity across lines without temporary venue reservations" do
        first_product = create_ticket_product(
          name: "First venue admission",
          etb_minor: 1_000,
          waitlist_enabled: false
        )
        second_product = create_ticket_product(
          name: "Second venue admission",
          etb_minor: 1_500,
          waitlist_enabled: true
        )
        @event_date.update!(venue_capacity: 1)
        inventory_reservations_before = Catalog::InventoryReservation.count
        venue_reservations_before = Catalog::VenueCapacityReservation.count

        result = call_selection(
          items: [
            { event_product_id: first_product.id, quantity: 1, answers: [], consents: [] },
            { event_product_id: second_product.id, quantity: 1, answers: [], consents: [] }
          ],
          key: "shared-venue-capacity-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :success?, error_detail(result)
        assert_equal "waitlist_available", result.value.next_action
        assert_equal [ second_product.id.to_s ], result.value.waitlist_product_ids
        assert_equal inventory_reservations_before, Catalog::InventoryReservation.count
        assert_equal venue_reservations_before, Catalog::VenueCapacityReservation.count
        assert_equal 0, @event_date.reload.held_venue_count
      end

      test "does not offer the waitlist when inventory is misconfigured" do
        product = create_ticket_product(
          name: "Misconfigured waitlist offer",
          etb_minor: 1_000,
          inventory_mode: "event_wide",
          capacity: 1,
          waitlist_enabled: true
        )
        product.inventories.delete_all

        result = call_selection(
          items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
          key: "misconfigured-inventory-#{SecureRandom.hex(4)}"
        )

        assert_predicate result, :failure?
        assert_equal "inventory_not_configured", result.error.code
        assert_equal I18n.t("orders.checkout.errors.inventory_not_configured"), result.error.message
        refute_includes result.error.message, "no inventory configured"
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "admission and reservation sales windows both close at the exact end time" do
        product = create_ticket_product(name: "Cutoff admission", etb_minor: 1_000)
        cutoff = @quoted_at
        product.update!(sales_end_at: cutoff)

        travel_to(cutoff) do
          result = call_selection(
            items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
            key: "admission-cutoff-#{SecureRandom.hex(4)}"
          )

          assert_predicate result, :failure?
          assert_equal "product_unavailable", result.error.code
          assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        end
      end

      test "unknown inventory preflight failures map to a safe validation error" do
        internal_message = "unpublished inventory internals"
        public_error = Create.allocate.send(
          :inventory_preflight_error,
          Core::BusinessError.new(internal_message, code: "future_checker_error", status: :conflict)
        )

        assert_equal "inventory_validation_failed", public_error.code
        assert_equal :unprocessable_entity, public_error.status
        assert_equal I18n.t("orders.checkout.errors.inventory_validation_failed"), public_error.message
        refute_includes public_error.message, internal_message
      end

      test "replays the same waitlist availability after inventory changes" do
        product = create_ticket_product(
          name: "Replay sold-out offer",
          etb_minor: 1_500,
          inventory_mode: "event_wide",
          capacity: 1,
          waitlist_enabled: true
        )
        inventory = product.inventories.find_by!(event_date_id: nil)
        inventory.update!(sold_count: 1)
        key = "replay-sold-out-#{SecureRandom.hex(4)}"
        items = [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ]

        first = call_selection(items:, key:)
        assert_predicate first, :success?, error_detail(first)
        inventory.update!(sold_count: 0)
        replay = call_selection(items:, key:)

        assert_predicate replay, :success?, error_detail(replay)
        assert_equal "waitlist_available", replay.value.next_action
        assert_equal [ product.id.to_s ], replay.value.waitlist_product_ids
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      test "requires purpose-bound OTP proof before committing a guest zero-total selection" do
        product = create_ticket_product(name: "Guest free admission", etb_minor: 0)
        phone = "+251911#{SecureRandom.random_number(1_000_000).to_s.rjust(6, "0")}"
        key = "guest-free-admission-#{SecureRandom.hex(6)}"
        users_before = Core::User.count

        result = Orders::AdmissionSelections::Create.call(
          event: @event,
          buyer: nil,
          idempotency_key: key,
          selection: {
            items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
            charge_currency: "ETB",
            guest: true,
            phone:,
            phone_confirmation: true,
            quoted_at: @quoted_at
          }
        )

        assert_predicate result, :failure?
        assert_equal "phone_verification_required", result.error.code
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event)
        assert_empty Core::User.where(phone: Core::PhoneIdentity::ResolveOrCreate.normalize(phone))
        assert_equal users_before, Core::User.count
      end

      test "rejects a supplied invalid guest OTP even for a paid selection" do
        product = create_ticket_product(name: "Guest paid admission", etb_minor: 1_500)
        phone = "+251911#{SecureRandom.random_number(1_000_000).to_s.rjust(6, "0")}"

        result = Orders::AdmissionSelections::Create.call(
          event: @event,
          buyer: nil,
          idempotency_key: "guest-paid-invalid-otp-#{SecureRandom.hex(6)}",
          selection: {
            items: [ { event_product_id: product.id, quantity: 1, answers: [], consents: [] } ],
            charge_currency: "ETB",
            guest: true,
            phone:,
            phone_confirmation: true,
            verification_token: "not-a-valid-purpose-bound-token",
            quoted_at: @quoted_at
          }
        )

        assert_predicate result, :failure?
        assert_equal "phone_verification_invalid", result.error.code
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event)
      end

      test "rolls back a consumed access code when quote pricing fails" do
        product = create_ticket_product(name: "Gated admission", etb_minor: 1_500, audience: "access_code")
        code = create_access_code(product.ticket_type, "ROLLBACK-#{SecureRandom.hex(4)}")

        result = call_selection(
          items: [
            {
              event_product_id: product.id, quantity: 1, answers: [], consents: [],
              audience_proof: { access_code: code.code }
            }
          ],
          currency: "USD",
          key: "rollback-admission-#{SecureRandom.hex(6)}"
        )

        assert_predicate result, :failure?
        assert_equal "unsupported_currency", result.error.code
        assert_equal 0, code.reload.used_count
        assert_empty Ticketing::Registration.where(ticket_type: product.ticket_type)
        assert_empty Orders::Order.where(event: @event, buyer_user: @buyer)
      end

      private

      def create_assigned_seated_ticket(amount_minor: 1_000)
        date = @event.event_dates.create!(
          starts_at: @quoted_at + 2.days, ends_at: @quoted_at + 2.days + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall),
          version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
          status: "published", published_at: @quoted_at,
          geometry: {
            "shapes" => [],
            "sections" => [ { "key" => "main", "label" => "Main" } ],
            "seats" => 4.times.map do |index|
              { "key" => "seat-#{index + 1}", "section_key" => "main", "row" => "A", "label" => (index + 1).to_s,
                "x" => 100 + index, "y" => 100 }
            end
          }
        )
        map = Events::EventDateSeatMap.replace_snapshot!(event_date: date, revision:)
        product = Catalog::Products::CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "Assigned multi-seat #{SecureRandom.hex(3)}", type: "ticket",
                                sales_start_at: @quoted_at - 1.hour, sales_end_at: @quoted_at + 1.day },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 2 },
          price_attributes: { type: "base", currency: "ETB", amount_minor:, active_from: @quoted_at - 1.hour },
          inventory_configuration: { mode: "unlimited" }
        ).value
        access = product.product_accesses.create!(event_date: date, type: "venue", seating_mode: "assigned_seating")
        Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
        activation = Catalog::Products::Activate.call(product:, actor: @actor)
        assert_predicate activation, :success?, activation.error&.message
        [ activation.value, date, map.event_seats.order(:seat_key).pluck(:id) ]
      end

      def seat_assignments(date, seat_ids, quantity: 2, admissions_per_unit: 2)
        seat_ids.first(quantity * admissions_per_unit).each_with_index.map do |seat_id, index|
          {
            event_date_id: date.id,
            package_unit_number: index / admissions_per_unit + 1,
            admission_position: index % admissions_per_unit + 1,
            seat_id:
          }
        end
      end

      def create_mixed_mode_seated_ticket
        seated_date = @event.event_dates.create!(
          starts_at: @quoted_at + 2.days, ends_at: @quoted_at + 2.days + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        ga_date = @event.event_dates.create!(
          starts_at: @quoted_at + 3.days, ends_at: @quoted_at + 3.days + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall),
          version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
          status: "published", published_at: @quoted_at,
          geometry: {
            "shapes" => [], "sections" => [ { "key" => "main", "label" => "Main" } ],
            "seats" => [ { "key" => "seat-one", "section_key" => "main", "row" => "A", "label" => "1",
                           "x" => 100, "y" => 100 } ]
          }
        )
        map = Events::EventDateSeatMap.replace_snapshot!(event_date: seated_date, revision:)
        product = Catalog::Products::CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "Mixed date mode #{SecureRandom.hex(3)}", type: "ticket",
                                schedule_change_refund_policy: "full_only",
                                sales_start_at: @quoted_at - 1.hour, sales_end_at: @quoted_at + 4.days },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          price_attributes: { type: "base", currency: "ETB", amount_minor: 1_000, active_from: @quoted_at - 1.hour },
          inventory_configuration: { mode: "unlimited" }
        ).value
        assigned_access = product.product_accesses.create!(
          event_date: seated_date, type: "venue", seating_mode: "assigned_seating"
        )
        product.product_accesses.create!(event_date: ga_date, type: "venue", seating_mode: "general_admission")
        Catalog::SeatSectionProduct.create!(product_access: assigned_access, section_key: "main")
        activated = Catalog::Products::Activate.call(product:, actor: @actor)
        assert_predicate activated, :success?, activated.error&.message
        [ activated.value, seated_date, ga_date, map.event_seats.sole.id ]
      end

      def call_selection(items:, key:, currency: "ETB", promotion_code: nil)
        assert defined?(Orders::AdmissionSelections::Create),
          "expected the admission-selection command (this assertion is the initial RED state)"

        operation = lambda do
          Orders::AdmissionSelections::Create.call(
            event: @event,
            buyer: @buyer,
            idempotency_key: key,
            selection: {
              items:,
              charge_currency: currency,
              promotion_code:,
              quoted_at: @quoted_at
            }
          )
        end

        # Each selected ticket has its own registration and hold lock workflow;
        # strict loading remains enabled, while Prosopite scanning is reserved
        # for read paths rather than these intentional per-line writes.
        ENV["N_PLUS_ONE"] == "1" ? Prosopite.pause(&operation) : operation.call
      end

      def admission_item(product)
        Orders::AdmissionSelectionEnvelope::Item.new(
          event_product_id: product.id.to_s,
          registration_id: nil,
          quantity: 1,
          selected_event_date_id: nil,
          event_date_ids: [],
          answers: [],
          consents: [],
          audience_proof: {},
          gift: nil,
          line_id: nil,
          seat_assignments: []
        )
      end

      def create_add_on_product(
        name:, type:, amount_minor:, inventory_mode:, capacity:, inventory_dates: [],
        access_dates: [], access_type: nil
      )
        product = Catalog::EventProduct.create!(
          event: @event,
          name:,
          type:,
          status: "active",
          inventory_mode:,
          schedule_change_refund_policy: "full_or_partial",
          min_per_order: 1
        )
        if amount_minor
          Catalog::ProductPrice.create!(
            event_product: product,
            type: "base",
            currency: "ETB",
            amount_minor:,
            active_from: @quoted_at - 1.minute
          )
        end
        if inventory_mode.in?(%w[event_wide event_wide_and_per_date])
          Catalog::ProductInventory.create!(event_product: product, capacity:)
        end
        if inventory_mode.in?(%w[per_date event_wide_and_per_date])
          inventory_dates.each do |event_date|
            Catalog::ProductInventory.create!(event_product: product, event_date:, capacity:)
          end
        end
        access_dates.each do |event_date|
          product.product_accesses.create!(event_date:, type: access_type)
        end
        product
      end

      def error_detail(result)
        return unless result.failure?

        "#{result.error.code}: #{result.error.message}"
      end

      def admission_item(product)
        Orders::AdmissionSelectionEnvelope::Item.new(
          event_product_id: product.id.to_s,
          registration_id: nil,
          quantity: 1,
          selected_event_date_id: nil,
          event_date_ids: [],
          answers: [],
          consents: [],
          audience_proof: {},
          gift: nil,
          line_id: nil,
          seat_assignments: []
        )
      end

      def create_add_on_product(
        name:, type:, amount_minor:, inventory_mode:, capacity:, inventory_dates: [],
        access_dates: [], access_type: nil
      )
        product = Catalog::EventProduct.create!(
          event: @event,
          name:,
          type:,
          status: "active",
          inventory_mode:,
          schedule_change_refund_policy: "full_or_partial",
          min_per_order: 1
        )
        if amount_minor
          Catalog::ProductPrice.create!(
            event_product: product,
            type: "base",
            currency: "ETB",
            amount_minor:,
            active_from: @quoted_at - 1.minute
          )
        end
        case inventory_mode
        when "event_wide"
          Catalog::ProductInventory.create!(event_product: product, capacity:)
        when "per_date"
          inventory_dates.each do |event_date|
            Catalog::ProductInventory.create!(event_product: product, event_date:, capacity:)
          end
        end
        access_dates.each do |event_date|
          product.product_accesses.create!(event_date:, type: access_type)
        end
        product
      end

      def create_ticket_product(
        name:, etb_minor:, usd_minor: nil, approval_mode: "automatic", audience: "public",
        inventory_mode: "unlimited", capacity: nil, waitlist_enabled: false,
        max_packages_per_user: nil, access_type: "venue", date_selection: "fixed"
      )
        product_result = Catalog::Products::CreateDraft.call(
          event: @event,
          actor: @actor,
          product_attributes: { name:, type: "ticket" },
          ticket_type_attributes: {
            audience:, approval_mode:, date_selection:,
            admissions_per_unit: 1, waitlist_enabled:, max_packages_per_user:
          },
          price_attributes: {
            type: "base", currency: "ETB", amount_minor: etb_minor, active_from: @quoted_at - 1.minute
          },
          inventory_configuration: { mode: inventory_mode, capacity: }
        )
        assert_predicate product_result, :success?, product_result.error&.message
        product = product_result.value
        access_attributes = { event_date: @event_date, type: access_type }
        access_attributes[:required_access_protection] = "public" if access_type == "stream"
        product.product_accesses.create!(access_attributes)
        product.prices.create!(
          type: "override", currency: "USD", amount_minor: usd_minor, active_from: @quoted_at - 1.minute
        ) if usd_minor
        activation = Catalog::Products::Activate.call(product:, actor: @actor)
        assert_predicate activation, :success?, activation.error&.message
        activation.value
      end

      def create_access_code(ticket_type, raw_code)
        Ticketing::AccessCode.create!(
          ticket_type:,
          code_digest: Ticketing::AccessCode.code_digest_for(event_id: @event.id, code: raw_code),
          max_uses: 1,
          used_count: 0,
          max_quantity_per_use: 1,
          active: true,
          code: raw_code
        )
      end

      def create_checkout_terms
        schedule = create_schedule(
          code: "admission_selection_#{SecureRandom.hex(5)}",
          schedule_type: "platform_default"
        )
        version = create_version(schedule, effective_from: @quoted_at - 1.day)
        create_component(
          version,
          component_type: "platform_commission",
          calculation_type: "explicit_zero",
          charged_to: "organizer",
          funded_by: "organizer",
          basis_type: nil,
          rate_bps: nil,
          label: "Platform commission"
        )
        create_component(
          version,
          component_type: "buyer_service_fee",
          calculation_type: "explicit_zero",
          charged_to: "buyer",
          funded_by: "buyer",
          basis_type: nil,
          rate_bps: nil,
          label: "Buyer service fee"
        )
        create_component(
          version,
          component_type: "processing_cost_recovery",
          calculation_type: "explicit_zero",
          charged_to: "buyer",
          funded_by: "buyer",
          basis_type: nil,
          rate_bps: nil,
          label: "Processing cost recovery"
        )
        sync_definition_digest(version)
        version.update!(status: "active", activated_by: @actor, activated_at: @quoted_at - 1.day)
      end
    end

    class CreateWaitlistConcurrencyTest < ActiveSupport::TestCase
      self.use_transactional_tests = false

      setup do
        @event = events_events(:ready_listing)
        @buyer = core_users(:attendee)
        manager = core_users(:super_admin)
        product = Catalog::Products::CreateDraft.call(
          event: @event,
          actor: manager,
          product_attributes: { name: "Concurrent admission offer #{SecureRandom.hex(4)}", type: "ticket" },
          ticket_type_attributes: {
            audience: "public", approval_mode: "automatic", date_selection: "fixed",
            admissions_per_unit: 1, waitlist_enabled: true
          },
          price_attributes: { currency: "ETB", amount_minor: 1_000, active_from: Time.current },
          inventory_configuration: { mode: "event_wide", capacity: 1 }
        ).value
        @product = product
        @ticket_type = product.ticket_type
        @event_date = @event.event_dates.create!(
          starts_at: 2.days.from_now,
          ends_at: 2.days.from_now + 3.hours,
          status: "scheduled"
        )
        @product.product_accesses.create!(event_date: @event_date, type: "venue")
        assert_predicate Catalog::Products::Activate.call(product: @product, actor: manager), :success?
        @product.reload
        @product.inventories.find_by!(event_date_id: nil).update!(sold_count: 1)
        @registration = Ticketing::Registration.create!(
          event: @event,
          ticket_type: @ticket_type,
          user: @buyer,
          created_by: @buyer,
          source: "self_service",
          identity_digest: SecureRandom.hex(32),
          package_quantity: 1,
          admissions_per_unit_snapshot: 1,
          party_size: 1,
          status: "waitlisted",
          waitlisted_at: Time.current,
          approved_at: Time.current,
          submitted_at: Time.current
        )
      end

      teardown do
        Catalog::InventoryReservation.where(registration_id: @registration&.id).delete_all
        Catalog::VenueCapacityReservation.where(registration_id: @registration&.id).delete_all
        Ticketing::Registration.where(id: @registration&.id).delete_all
        Core::AuditLog.where(auditable_id: [ @registration&.id, @product&.id ]).delete_all
        Core::OutboxEvent.where(aggregate_id: [ @registration&.id, @product&.id ]).delete_all
        Catalog::ProductInventory.where(event_product_id: @product&.id).delete_all
        Catalog::ProductAccess.where(event_product_id: @product&.id).delete_all
        Catalog::ProductPrice.where(event_product_id: @product&.id).delete_all
        Ticketing::TicketType.where(id: @ticket_type&.id).delete_all
        Catalog::EventProduct.where(id: @product&.id).delete_all
        Events::EventDate.where(id: @event_date&.id).delete_all
      end

      test "waitlist offer work and admission inventory preflight serialize on the ticket type" do
        race = run_database_race do |index|
          if index.zero?
            Ticketing::Waitlist::OfferNext.call(
              ticket_type: Ticketing::TicketType.find(@ticket_type.id),
              idempotency_key: "offer-vs-selection-#{SecureRandom.hex(4)}"
            )
          else
            Orders::AdmissionSelections::Create.call(
              event: Events::Event.find(@event.id),
              buyer: Core::User.find(@buyer.id),
              idempotency_key: "selection-vs-offer-#{SecureRandom.hex(4)}",
              selection: {
                items: [ { event_product_id: @product.id, quantity: 1, answers: [], consents: [] } ],
                charge_currency: "ETB"
              }
            )
          end
        end

        assert_empty race.errors, race.errors.inspect
        assert race.results.all?(&:success?)
        assert_equal "waitlisted", Ticketing::Registration.find(@registration.id).status
        assert_equal 1, Catalog::ProductInventory.where(event_product_id: @product.id).sole.sold_count
        assert_equal 0, Catalog::ProductInventory.where(event_product_id: @product.id).sole.held_count
        assert_equal 0, Catalog::InventoryReservation.where(
          product_inventory_id: Catalog::ProductInventory.where(event_product_id: @product.id).select(:id),
          status: %w[held processing]
        ).count
      end
    end
  end
end
