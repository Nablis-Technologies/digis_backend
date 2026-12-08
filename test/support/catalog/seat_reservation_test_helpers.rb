# frozen_string_literal: true

module Catalog
  module SeatReservationTestHelpers
    private

    def setup_seat_checkout(admissions_per_unit: 2, quantity: 1, seat_count: 4, create_order: true,
      event_date_count: 1, buyer: core_users(:attendee), event: events_events(:ready_listing))
      Prosopite.pause do
        setup_seat_checkout_records(
          admissions_per_unit:, quantity:, seat_count:, create_order:, event_date_count:, buyer:, event:
        )
      end
    end

    def setup_seat_checkout_records(admissions_per_unit:, quantity:, seat_count:, create_order:, event_date_count:, buyer:, event:)
      @seat_event = event
      @seat_dates = event_date_count.times.map do |index|
        starts_at = 2.days.from_now + index.days
        @seat_event.event_dates.create!(
          starts_at:, ends_at: starts_at + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
      end
      @seat_date = @seat_dates.first
      seat_geometry = seat_count.times.map do |index|
        {
          "key" => "seat-#{index + 1}", "section_key" => "main", "row" => "A",
          "label" => (index + 1).to_s, "x" => 100 + index, "y" => 100
        }
      end
      revision = Events::VenueSeatMapRevision.create!(
        venue: events_venues(:main_hall),
        version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
        status: "published", published_at: Time.current,
        geometry: { "shapes" => [], "sections" => [ { "key" => "main", "label" => "Main" } ],
                    "seats" => seat_geometry }
      )
      @seat_maps_by_date = @seat_dates.index_with do |event_date|
        Events::EventDateSeatMap.replace_snapshot!(event_date:, revision:)
      end
      @seat_map = @seat_maps_by_date.fetch(@seat_date)
      @seat_product = Catalog::Products::CreateDraft.call(
        event: @seat_event, actor: core_users(:super_admin),
        product_attributes: { name: "Seat reservation test #{SecureRandom.hex(3)}", type: "ticket",
                              sales_start_at: 1.hour.ago, sales_end_at: 1.day.from_now },
        ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                  admissions_per_unit: },
        price_attributes: { type: "base", currency: "ETB", amount_minor: 1_000, active_from: 1.hour.ago },
        inventory_configuration: { mode: "unlimited" }
      ).value
      @seat_accesses = @seat_dates.map do |event_date|
        access = @seat_product.product_accesses.create!(
          event_date:, type: "venue", seating_mode: "assigned_seating"
        )
        Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
        access
      end
      @seat_access = @seat_accesses.first
      if @seat_dates.many?
        allocations = Array.new(@seat_dates.length, 10_000 / @seat_dates.length)
        allocations[-1] += 10_000 - allocations.sum
        @seat_dates.zip(allocations).each do |event_date, allocation_basis_points|
          @seat_product.product_date_allocations.create!(event_date:, allocation_basis_points:)
        end
      end
      activated = Catalog::Products::Activate.call(product: @seat_product, actor: core_users(:super_admin))
      raise activated.error.message if activated.failure?

      @seat_product = activated.value
      return unless create_order

      @seat_order = create_seat_order(quantity:, admissions_per_unit:, buyer:)
      @seat_order_item = @seat_order.order_items.sole
      @seat_expires_at = @seat_order.expires_at
    end

    def create_seat_order(quantity:, admissions_per_unit:, buyer: core_users(:attendee))
      amount = 1_000 * quantity
      order = Orders::Order.create!(
        event: @seat_event,
        buyer_user: buyer,
        sales_channel: "online",
        status: "draft",
        charge_currency: "ETB",
        commercial_signature: "a" * 64,
        subtotal_minor: amount,
        discount_minor: 0,
        subsidy_minor: 0,
        fee_minor: 0,
        tax_minor: 0,
        adjustment_minor: 0,
        total_minor: amount,
        settlement_currency: "ETB",
        settlement_total_minor: amount,
        exchange_rate: 1,
        exchange_rate_source: "same_currency",
        expires_at: 10.minutes.from_now,
        idempotency_key_digest: SecureRandom.hex(32),
        creation_request_digest: SecureRandom.hex(32)
      )
      order.order_items.create!(
        event_product: @seat_product,
        name_snapshot: @seat_product.name,
        type_snapshot: "ticket",
        quantity:,
        admissions_per_unit_snapshot: admissions_per_unit,
        base_currency: "ETB",
        base_unit_amount_minor: 1_000,
        charge_currency: "ETB",
        charge_unit_amount_minor: 1_000,
        exchange_rate: 1,
        discount_minor: 0,
        total_minor: amount,
        fulfillment_status: "pending"
      )
      order
    end

    def seat_hold_assignments(event_date: @seat_date, seat_map: @seat_map)
      seat_ids = seat_map.event_seats.order(:seat_key).pluck(:id)
      @seat_order_item.quantity.times.flat_map do |unit|
        @seat_order_item.admissions_per_unit_snapshot.times.map do |position|
          Orders::AdmissionSelectionEnvelope::SeatAssignment.new(
            event_date_id: event_date.id.to_s,
            package_unit_number: unit + 1,
            admission_position: position + 1,
            seat_id: seat_ids.fetch(unit * @seat_order_item.admissions_per_unit_snapshot + position).to_s
          )
        end
      end
    end

    def reserve_seat_holds(assignments: seat_hold_assignments, event_date: @seat_date)
      result = Catalog::Inventory::ReserveSeats.call(
        reservation_group_id: @seat_order_item.id,
        order_item: @seat_order_item,
        event_date_id: event_date.id,
        seat_assignments: assignments,
        expires_at: @seat_expires_at
      )
      warn seat_reservation_diagnostic(assignments:, event_date:) if
        result.failure? && result.error.code == "seat_reservation_invalid"
      result
    end

    def seat_reservation_diagnostic(assignments:, event_date:)
      order_status, persisted_expiry = Orders::Order.where(id: @seat_order.id).pick(:status, :expires_at)
      item_type, item_status, quantity, admissions = Orders::OrderItem.where(id: @seat_order_item.id)
        .pick(:type_snapshot, :fulfillment_status, :quantity, :admissions_per_unit_snapshot)
      request_expiry = @seat_expires_at&.to_time&.utc
      canonical_request_expiry = request_expiry&.round(6)
      canonical_persisted_expiry = persisted_expiry&.to_time&.utc&.round(6)
      slots = assignments.map { |assignment| [ assignment.package_unit_number, assignment.admission_position ] }
      "[seat-reservation-test-diagnostic] " + {
        item_persisted: @seat_order_item.persisted?,
        item_type:, item_status:, order_status:,
        request_expiry: request_expiry&.iso8601(9),
        persisted_expiry: persisted_expiry&.iso8601(9),
        canonical_request_expiry: canonical_request_expiry&.iso8601(9),
        canonical_persisted_expiry: canonical_persisted_expiry&.iso8601(9),
        expiry_delta_ns: (persisted_expiry.to_time.to_r - request_expiry.to_r) * 1_000_000_000,
        canonical_expiry_matches: canonical_request_expiry == canonical_persisted_expiry,
        expiry_in_future: request_expiry && request_expiry > Time.current,
        quantity:, admissions_per_unit: admissions,
        assignment_count: assignments.length, slot_count: slots.uniq.length,
        expected_slot_count: quantity.to_i * admissions.to_i,
        dates_match: assignments.all? { |assignment| assignment.event_date_id.to_s == event_date.id.to_s },
        unique_seat_count: assignments.map(&:seat_id).uniq.length
      }.inspect
    end

    def issue_seated_ticket(unit_number: 1)
      prepare_seat_order_for_fulfillment!
      issued = Ticketing::Packages::Issue.call(order_item: @seat_order_item, unit_number:)
      raise issued.error.message if issued.failure?

      issued.value
    end

    def prepare_seat_order_for_fulfillment!
      Prosopite.pause do
        @seat_dates.each do |event_date|
          reserve = reserve_seat_holds(
            assignments: seat_hold_assignments(
              event_date:, seat_map: @seat_maps_by_date.fetch(event_date)
            ),
            event_date:
          )
          raise reserve.error.message if reserve.failure?
        end
        committed = Catalog::Inventory::CommitSeats.call(reservation_group_id: @seat_order_item.id)
        raise committed.error.message if committed.failure?

        @seat_order.update!(status: "fulfilled", paid_at: Time.current)
        @seat_order_item.update!(fulfillment_status: "fulfilled")
      end
    end
  end
end
