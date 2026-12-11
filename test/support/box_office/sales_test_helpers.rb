# frozen_string_literal: true

module BoxOffice
  module SalesTestHelpers
    def setup_box_office_sale_context
      @event = events_events(:ready_listing)
      @event.update!(status: "published")
      @actor = core_users(:super_admin)
      @phone = "+251911#{SecureRandom.random_number(1_000_000).to_s.rjust(6, "0")}"
      create_messaging_policy
      create_box_office_checkout_terms

      @event_date = @event.event_dates.create!(
        starts_at: 2.days.from_now,
        ends_at: 2.days.from_now + 3.hours,
        status: "scheduled",
        venue: events_venues(:main_hall)
      )
      draft = Catalog::Products::CreateDraft.call(
        event: @event,
        actor: @actor,
        product_attributes: {
          name: "Box office ticket #{SecureRandom.hex(3)}",
          type: "ticket",
          sales_start_at: 1.hour.ago,
          sales_end_at: 1.day.from_now
        },
        ticket_type_attributes: {
          audience: "public", approval_mode: "automatic", date_selection: "fixed",
          admissions_per_unit: 1
        },
        price_attributes: { type: "base", currency: "ETB", amount_minor: 1_000, active_from: 1.hour.ago },
        inventory_configuration: { mode: "unlimited" }
      )
      raise draft.error.message if draft.failure?

      draft.value.product_accesses.create!(event_date: @event_date, type: "venue")
      activated = Catalog::Products::Activate.call(product: draft.value, actor: @actor)
      raise activated.error.message if activated.failure?

      @product = activated.value
      @items = [ {
        event_product_id: @product.id,
        quantity: 1,
        answers: [],
        consents: [],
        audience_proof: {}
      } ]
    end

    def box_office_sale(tender:, phone: @phone, key: "box-office-sale-#{SecureRandom.hex(5)}", actor: @actor)
      BoxOffice::Sales::Create.call(
        event: @event,
        actor:,
        attendee_phone: phone,
        items: @items,
        tender:,
        idempotency_key: key
      )
    end

    private

    def create_box_office_checkout_terms
      schedule = create_schedule(
        code: "box_office_#{SecureRandom.hex(5)}",
        schedule_type: "platform_default"
      )
      version = create_version(schedule, effective_from: 1.day.ago)
      [
        [ "platform_commission", "organizer" ],
        [ "buyer_service_fee", "buyer" ],
        [ "processing_cost_recovery", "buyer" ]
      ].each do |component_type, payer|
        create_component(
          version,
          component_type:,
          calculation_type: "explicit_zero",
          charged_to: payer,
          funded_by: payer,
          basis_type: nil,
          rate_bps: nil,
          label: component_type.humanize
        )
      end
      sync_definition_digest(version)
      version.update!(status: "active", activated_by: @actor, activated_at: 1.day.ago)
    end
  end
end
