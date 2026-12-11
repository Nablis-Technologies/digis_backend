# frozen_string_literal: true

module Ticketing
  module PackageWorkflowTestHelpers
    def setup_package_workflow(admissions_per_unit: 3, delegation_enabled: true, transferable: true,
      assigned_seating: false, sales_channel: "online")
      @event = events_events(:ready_listing)
      @owner = core_users(:attendee)
      @recipient = core_users(:core_admin)
      @other_user = core_users(:support)
      @manager = core_users(:super_admin)
      @assigned_seating = assigned_seating
      @product = create_package_product(admissions_per_unit:, delegation_enabled:, transferable:, assigned_seating:)
      @registration = create_confirmed_registration
      @ticket = create_issued_ticket(sales_channel:)
    end

    private

    def create_package_product(admissions_per_unit:, delegation_enabled:, transferable:, assigned_seating: false)
      product = Catalog::Products::CreateDraft.call(
        event: @event,
        actor: @manager,
        product_attributes: { name: "Workflow ticket #{SecureRandom.hex(4)}", type: "ticket" },
        ticket_type_attributes: {
          audience: "public",
          approval_mode: "automatic",
          date_selection: "fixed",
          admissions_per_unit:,
          delegation_enabled:,
          transferable:
        },
        inventory_configuration: { mode: "unlimited" }
      ).value
      event_date = @event.event_dates.create!(
        starts_at: 2.days.from_now,
        ends_at: 2.days.from_now + 4.hours,
        status: "scheduled",
        venue: assigned_seating ? events_venues(:main_hall) : nil
      )
      if assigned_seating
        revision = Events::VenueSeatMapRevision.create!(
          venue: event_date.venue,
          version: Events::VenueSeatMapRevision.where(venue: event_date.venue).maximum(:version).to_i + 1,
          status: "published",
          published_at: Time.current,
          geometry: {
            "shapes" => [],
            "sections" => [ { "key" => "main", "label" => "Main" } ],
            "seats" => admissions_per_unit.times.map do |index|
              { "key" => "seat-#{index + 1}", "section_key" => "main", "row" => "A",
                "label" => (index + 1).to_s, "x" => 100 + index, "y" => 100 }
            end
          }
        )
        @seat_map = Events::EventDateSeatMap.replace_snapshot!(event_date:, revision:)
        access = product.product_accesses.create!(event_date:, type: "venue", usage_limit: 1,
          seating_mode: "assigned_seating")
        Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
        Catalog::ProductPrice.create!(
          event_product: product,
          type: "base",
          currency: "ETB",
          amount_minor: 3_000,
          active_from: 1.hour.ago
        )
        activated = Catalog::Products::Activate.call(product:, actor: @manager)
        raise activated.error.message if activated.failure?

        product = activated.value
        @seat_access = access
      else
        product.product_accesses.create!(event_date:, type: "venue", usage_limit: 1)
      end
      @seat_date = event_date if assigned_seating
      product
    end

    def create_confirmed_registration
      attributes = {
        event: @event,
        ticket_type: @product.ticket_type,
        user: @owner,
        created_by: @owner,
        source: "self_service",
        identity_digest: SecureRandom.hex(32),
        package_quantity: 1,
        admissions_per_unit_snapshot: @product.ticket_type.admissions_per_unit,
        party_size: @product.ticket_type.admissions_per_unit,
        status: "confirmed",
        submitted_at: Time.current,
        confirmed_at: Time.current
      }
      return Ticketing::Registration.create!(attributes.merge(idempotency_request_digest: SecureRandom.hex(32))) if
        Ticketing::Registration.column_names.include?("idempotency_request_digest")

      values = {
        "id" => SecureRandom.uuid,
        "event_id" => @event.id,
        "ticket_type_id" => @product.ticket_type.id,
        "user_id" => @owner.id,
        "created_by_id" => @owner.id,
        "source" => "self_service",
        "identity_digest" => attributes.fetch(:identity_digest),
        "package_quantity" => attributes.fetch(:package_quantity),
        "admissions_per_unit_snapshot" => attributes.fetch(:admissions_per_unit_snapshot),
        "party_size" => attributes.fetch(:party_size),
        "status" => "confirmed",
        "submitted_at" => attributes.fetch(:submitted_at),
        "confirmed_at" => attributes.fetch(:confirmed_at),
        "created_at" => Time.current,
        "updated_at" => Time.current
      }
      Ticketing::Registration.insert_all!([ values ])
      Ticketing::Registration.find(values.fetch("id"))
    end

    def create_issued_ticket(sales_channel: "online")
      order_id = SecureRandom.uuid
      order_attributes = {
          id: order_id,
          event_id: @event.id,
          buyer_user_id: @owner.id,
          sales_channel:,
          status: "draft",
          charge_currency: "ETB",
          subtotal_minor: 3_000,
          discount_minor: 0,
          subsidy_minor: 0,
          fee_minor: 0,
          tax_minor: 0,
          adjustment_minor: 0,
          total_minor: 3_000,
          settlement_currency: "ETB",
          settlement_total_minor: 3_000,
          exchange_rate: 1,
          exchange_rate_source: "same_currency",
          exchange_rate_expires_at: 10.minutes.from_now,
          expires_at: 10.minutes.from_now,
          idempotency_key_digest: SecureRandom.hex(32),
          creation_request_digest: SecureRandom.hex(32),
          created_at: Time.current,
          updated_at: Time.current
      }
      if Orders::Order.column_names.include?("commercial_signature")
        order = Orders::Order.create!(order_attributes.merge(commercial_signature: "a" * 64))
      else
        Orders::Order.insert_all!([ order_attributes.stringify_keys ])
        order = Orders::Order.find(order_id)
      end
      item = Orders::OrderItem.create!(
        order:,
        event_product: @product,
        registration: @registration,
        name_snapshot: @product.name,
        type_snapshot: "ticket",
        quantity: 1,
        admissions_per_unit_snapshot: @product.ticket_type.admissions_per_unit,
        base_currency: "ETB",
        base_unit_amount_minor: 3_000,
        charge_currency: "ETB",
        charge_unit_amount_minor: 3_000,
        exchange_rate: 1,
        discount_minor: 0,
        total_minor: 3_000,
        fulfillment_status: @assigned_seating ? "pending" : "fulfilled"
      )
      if @assigned_seating
        seat_ids = @seat_map.event_seats.order(:seat_key).pluck(:id)
        reserved = Catalog::Inventory::ReserveSeats.call(
          reservation_group_id: item.id,
          order_item: item,
          event_date_id: @seat_date.id,
          seat_assignments: seat_ids.first(@product.ticket_type.admissions_per_unit).each_with_index.map do |seat_id, index|
            { event_date_id: @seat_date.id, package_unit_number: 1, admission_position: index + 1, seat_id: }
          end,
          expires_at: order.expires_at
        )
        raise reserved.error.message if reserved.failure?
        committed = Catalog::Inventory::CommitSeats.call(reservation_group_id: item.id)
        raise committed.error.message if committed.failure?
        item.update!(fulfillment_status: "fulfilled")
      end
      order.update_columns(status: "fulfilled", paid_at: Time.current)

      Ticketing::Packages::Issue.call(order_item: item, unit_number: 1).value
    end

    def activate_delegated_ticket(assignments: { 1 => @recipient, 2 => nil, 3 => nil }, key: "delegate-test")
      Ticketing::Delegations::Activate.call(
        ticket: @ticket,
        actor: @owner,
        assignments:,
        idempotency_key: key
      )
    end

    def credential_at(position)
      @ticket.reload.current_credential_generation.credentials.includes(:admission_slot).find do |credential|
        credential.admission_slot.position == position
      end
    end
  end
end
