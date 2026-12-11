# frozen_string_literal: true

require "test_helper"

module Catalog
  module Products
    class LifecycleTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @other_event = events_events(:draft_concert)
        @actor = core_users(:super_admin)
      end

      test "create replay is scoped to the event and requires the same request" do
        key = "catalog-create-#{SecureRandom.uuid}"

        first = create_draft(event: @event, name: "Festival Pass", idempotency_key: key)
        replay = create_draft(event: @event, name: "Festival Pass", idempotency_key: key)
        conflict = create_draft(event: @event, name: "Different Product", idempotency_key: key)
        other_event = create_draft(event: @other_event, name: "Other Event Pass", idempotency_key: key)

        assert first.success?
        assert replay.success?
        assert_equal first.value.id, replay.value.id
        assert conflict.failure?
        assert_match(/different request/i, conflict.error.message)
        assert other_event.success?
        refute_equal first.value.id, other_event.value.id
      end

      test "create stores digests rather than the raw idempotency key" do
        raw_key = " secret-client-key "

        result = create_draft(event: @event, name: "Digest Pass", idempotency_key: raw_key)

        assert result.success?
        product = result.value.reload
        assert_equal Digest::SHA256.hexdigest(raw_key.strip), product.idempotency_key_digest
        assert_match(/\A[0-9a-f]{64}\z/, product.creation_request_digest)
        refute_includes product.attributes.values, raw_key
        refute_includes product.attributes.values, raw_key.strip
      end

      test "invalid idempotency key returns a service failure" do
        result = create_draft(
          event: @event,
          name: "Invalid Key Pass",
          idempotency_key: "x" * 256
        )

        assert result.failure?
        assert_match(/exceeds 255 bytes/i, result.error.message)
      end

      test "creation writes one atomic audit record across a replay" do
        key = "catalog-audit-#{SecureRandom.uuid}"
        product_id = nil
        operation = lambda do
          create_draft(event: @event, name: "Audited Pass", idempotency_key: key).tap do |result|
            product_id ||= result.value&.id
          end
        end

        assert_audit_idempotent(
          operation,
          action: "catalog.product.created",
          auditable_type: "Catalog::EventProduct",
          auditable_id: -> { product_id }
        )
      end

      test "activation is idempotent and accepts a price active at the scheduled sales start" do
        sales_start = 2.days.from_now
        created = create_draft(
          event: @event,
          name: "Scheduled Pass",
          product_attributes: { sales_start_at: sales_start },
          price_attributes: {
            type: "base",
            currency: "ETB",
            amount_minor: 1_000,
            active_from: sales_start
          }
        )
        assert created.success?

        first = Activate.call(product: created.value, actor: @actor)
        replay = Activate.call(product: created.value.reload, actor: @actor)

        assert first.success?
        assert replay.success?
        assert_equal "active", created.value.reload.status
        assert_equal 1, Core::OutboxEvent.where(
          event_type: "catalog.product.activated", aggregate_id: created.value.id
        ).count
      end

      test "assigned_seating_ticket_requires_a_mapped_section_before_activation" do
        date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                          status: "scheduled", venue: events_venues(:main_hall))
        revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall), version: 1, status: "published", published_at: Time.current,
          geometry: { "shapes" => [], "sections" => [], "seats" => [] }
        )
        map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
        map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
        product = CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "Reserved pass", type: "ticket", sales_end_at: 1.hour.from_now },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          price_attributes: { type: "base", currency: "ETB", amount_minor: 500, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        ).value
        access = product.product_accesses.create!(event_date: date, type: "venue", seating_mode: "assigned_seating")

        missing_mapping = Activate.call(product:, actor: @actor)
        assert missing_mapping.failure?
        assert_equal "draft", product.reload.status

        mapping = Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
        destination = CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "Later tier", type: "ticket", sales_start_at: 2.hours.from_now,
                                sales_end_at: 3.hours.from_now },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          inventory_configuration: { mode: "unlimited" }
        ).value
        destination_access = destination.product_accesses.create!(event_date: date, type: "venue",
          seating_mode: "assigned_seating")

        activated = Activate.call(product: product.reload, actor: @actor)
        assert activated.success?, activated.error&.message
        assert_equal "active", product.reload.status

        assert_not mapping.update(product_access: destination_access)
        assert mapping.errors[:base].present? || mapping.errors[:product_access].present?
        assert_equal access.id, mapping.reload.product_access_id

        assert_not mapping.destroy
        assert mapping.errors[:base].present? || mapping.errors[:product_access].present?
        assert_predicate mapping, :persisted?

        access.update!(seating_mode: "general_admission")
        assert_not Catalog::SeatSectionProduct.exists?(mapping.id)
      end

      test "stale_draft_product_cannot_enable_assigned_access_after_activation" do
        date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                          status: "scheduled", venue: events_venues(:main_hall))
        revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall), version: 1, status: "published", published_at: Time.current,
          geometry: { "shapes" => [], "sections" => [], "seats" => [] }
        )
        Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
        product = CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "GA before activation", type: "ticket" },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          price_attributes: { type: "base", currency: "ETB", amount_minor: 500, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        ).value
        access = product.product_accesses.create!(event_date: date, type: "venue")
        stale_access = Catalog::ProductAccess.find(access.id)
        stale_draft = stale_access.event_product
        assert_equal "draft", stale_draft.status

        activated = Activate.call(product: Catalog::EventProduct.find(product.id), actor: @actor)
        assert activated.success?, activated.error&.message
        assert_equal "active", Catalog::EventProduct.find(product.id).status

        attempted = Catalog::ProductAccess.new(event_product: stale_draft, event_date: date, type: "venue",
          seating_mode: "assigned_seating")

        assert_not attempted.valid?
        assert attempted.errors[:seating_mode].present?
      end

      test "stale_active_product_cannot_add_mappings_after_retirement" do
        date = @event.event_dates.create!(starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
                                          status: "scheduled", venue: events_venues(:main_hall))
        revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall), version: 1, status: "published", published_at: Time.current,
          geometry: { "shapes" => [], "sections" => [], "seats" => [] }
        )
        map = Events::EventDateSeatMap.create!(event_date: date, venue_seat_map_revision: revision)
        map.event_seats.create!(seat_key: "a1", section_key: "main", row_label: "A", seat_label: "1", x: 1, y: 1)
        product = CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "Retired assigned pass", type: "ticket" },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          price_attributes: { type: "base", currency: "ETB", amount_minor: 500, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        ).value
        access = product.product_accesses.create!(event_date: date, type: "venue", seating_mode: "assigned_seating")
        mapping = Catalog::SeatSectionProduct.create!(product_access: access, section_key: "main")
        activated = Activate.call(product:, actor: @actor)
        assert activated.success?, activated.error&.message
        stale_access = Catalog::ProductAccess.includes(:event_product).find(access.id)
        assert_equal "active", stale_access.event_product.status
        Events::EventDateSeatMap.transaction { map.freeze_inventory!(at: Time.current) }

        retired = Deactivate.call(product: Catalog::EventProduct.find(product.id), actor: @actor)
        assert retired.success?, retired.error&.message
        assert_equal "general_admission", access.reload.seating_mode
        assert_not Catalog::SeatSectionProduct.exists?(mapping.id)

        attempted = Catalog::SeatSectionProduct.new(product_access: stale_access, section_key: "main")
        assert_not attempted.valid?
        assert attempted.errors[:product_access].present?
      end

      test "only active products can be retired and retirement is idempotent" do
        draft = create_draft(event: @event, name: "Draft Pass").value

        invalid = Deactivate.call(product: draft, actor: @actor)
        assert invalid.failure?
        assert_equal "draft", draft.reload.status

        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        assert Activate.call(product: draft, actor: @actor).success?

        first = Deactivate.call(product: draft.reload, actor: @actor)
        replay = Deactivate.call(product: draft.reload, actor: @actor)

        assert first.success?
        assert replay.success?
        assert_equal "retired", draft.reload.status
        assert_equal 1, Core::OutboxEvent.where(
          event_type: "catalog.product.retired", aggregate_id: draft.id
        ).count
      end

      test "activation rejects a product with unzoned venue access when zones are enabled" do
        draft = create_draft(event: @event, name: "Zoned Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                         ends_at: 1.day.from_now + 4.hours)
        Events::AccessZone.create!(event: @event, event_date: date, code: "MAIN",
                                   name: "Main Gate", type: "venue", sort_order: 0)
        draft.product_accesses.create!(event_date: date, type: "venue", usage_limit: 1)

        result = Activate.call(product: draft, actor: @actor)

        assert result.failure?
        assert_match(/zone grant/i, result.error.message)
        assert_equal "draft", draft.reload.status
      end

      test "activation rejects a ticket product without event-date admission coverage" do
        result = Catalog::Products::CreateDraft.call(
          event: @event,
          actor: @actor,
          product_attributes: { name: "Uncovered ticket", type: "ticket" },
          ticket_type_attributes: {
            audience: "public", approval_mode: "automatic", date_selection: "fixed", admissions_per_unit: 1
          },
          price_attributes: { currency: "ETB", amount_minor: 1_000, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        )
        assert result.success?, result.error&.message

        activated = Activate.call(product: result.value, actor: @actor)

        assert activated.failure?
        assert_match(/at least one event date/i, activated.error.message)
        assert_equal "draft", result.value.reload.status
      end

      test "activation succeeds when zoned venue access has an explicit zone grant" do
        draft = create_draft(event: @event, name: "Granted Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                         ends_at: 1.day.from_now + 4.hours)
        zone = Events::AccessZone.create!(event: @event, event_date: date, code: "VIP",
                                          name: "VIP Gate", type: "venue", sort_order: 0)
        access = draft.product_accesses.create!(event_date: date, type: "venue", usage_limit: 1)
        access.product_access_zones.create!(access_zone: zone)

        result = Activate.call(product: draft, actor: @actor)

        assert result.success?, result.error&.message
        assert_equal "active", draft.reload.status
      end

      test "activation batches active zone lookup for multiple accesses" do
        draft = create_draft(event: @event, name: "Multi Access Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                         ends_at: 1.day.from_now + 4.hours)
        venue_zone = Events::AccessZone.create!(event: @event, event_date: date,
                                                code: "VENUE", name: "Venue Gate",
                                                type: "venue", sort_order: 0)
        parking_zone = Events::AccessZone.create!(event: @event, event_date: date,
                                                  code: "PARKING", name: "Parking",
                                                  type: "parking", sort_order: 1)
        venue_access = draft.product_accesses.create!(event_date: date, type: "venue")
        parking_access = draft.product_accesses.create!(event_date: date, type: "parking")
        venue_access.product_access_zones.create!(access_zone: venue_zone)
        parking_access.product_access_zones.create!(access_zone: parking_zone)

        result = Activate.call(product: draft, actor: @actor)

        assert result.success?, result.error&.message
        assert_equal "active", draft.reload.status
      end

      test "activation rejects a multi-date fixed product without date allocations" do
        draft = create_draft(event: @event, name: "Alloc Gate Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date_one = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                             ends_at: 1.day.from_now + 4.hours)
        date_two = Events::EventDate.create!(event: @event, starts_at: 2.days.from_now,
                                             ends_at: 2.days.from_now + 4.hours)
        draft.product_accesses.create!(event_date: date_one, type: "venue")
        draft.product_accesses.create!(event_date: date_two, type: "venue")

        result = Activate.call(product: draft, actor: @actor)

        assert result.failure?
        assert_match(/allocation/i, result.error.message)
        assert_equal "draft", draft.reload.status
      end

      test "activation succeeds when allocations cover every granted date" do
        draft = create_draft(event: @event, name: "Alloc Covered Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date_one = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                             ends_at: 1.day.from_now + 4.hours)
        date_two = Events::EventDate.create!(event: @event, starts_at: 2.days.from_now,
                                             ends_at: 2.days.from_now + 4.hours)
        draft.product_accesses.create!(event_date: date_one, type: "venue")
        draft.product_accesses.create!(event_date: date_two, type: "venue")
        draft.product_date_allocations.create!(event_date: date_one, allocation_basis_points: 5_000)
        draft.product_date_allocations.create!(event_date: date_two, allocation_basis_points: 5_000)

        result = Activate.call(product: draft, actor: @actor)

        assert result.success?, result.error&.message
        assert_equal "active", draft.reload.status
      end

      test "activation rejects a multi-date product with partial allocation coverage" do
        draft = create_draft(event: @event, name: "Partial Alloc Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date_one = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                             ends_at: 1.day.from_now + 4.hours)
        date_two = Events::EventDate.create!(event: @event, starts_at: 2.days.from_now,
                                             ends_at: 2.days.from_now + 4.hours)
        date_three = Events::EventDate.create!(event: @event, starts_at: 3.days.from_now,
                                               ends_at: 3.days.from_now + 4.hours)
        draft.product_accesses.create!(event_date: date_one, type: "venue")
        draft.product_accesses.create!(event_date: date_two, type: "venue")
        draft.product_accesses.create!(event_date: date_three, type: "venue")
        draft.product_date_allocations.create!(event_date: date_one, allocation_basis_points: 10_000)

        result = Activate.call(product: draft, actor: @actor)

        assert result.failure?
        assert_match(/allocation/i, result.error.message)
        assert_equal "draft", draft.reload.status
      end

      test "activation succeeds for a single-date product without allocations" do
        draft = create_draft(event: @event, name: "Single Date Pass").value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                         ends_at: 1.day.from_now + 4.hours)
        draft.product_accesses.create!(event_date: date, type: "venue")

        result = Activate.call(product: draft, actor: @actor)

        assert result.success?, result.error&.message
        assert_equal "active", draft.reload.status
      end

      test "activation succeeds for a choose_one ticket product without allocations" do
        created = Catalog::Products::CreateDraft.call(
          event: @event,
          actor: @actor,
          product_attributes: { name: "Pick A Day Pass", type: "ticket" },
          ticket_type_attributes: {
            audience: "public", approval_mode: "automatic", date_selection: "choose_one",
            admissions_per_unit: 1
          },
          price_attributes: { currency: "ETB", amount_minor: 1_000, active_from: 1.hour.ago },
          inventory_configuration: { mode: "unlimited" }
        )
        assert created.success?, created.error&.message
        draft = created.value
        date_one = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                             ends_at: 1.day.from_now + 4.hours)
        date_two = Events::EventDate.create!(event: @event, starts_at: 2.days.from_now,
                                             ends_at: 2.days.from_now + 4.hours)
        draft.product_accesses.create!(event_date: date_one, type: "venue")
        draft.product_accesses.create!(event_date: date_two, type: "venue")

        result = Activate.call(product: draft, actor: @actor)

        assert result.success?, result.error&.message
        assert_equal "active", draft.reload.status
      end

      test "activation succeeds for a full_only multi-date product without allocations" do
        draft = create_draft(
          event: @event,
          name: "Full Only Pass",
          product_attributes: { schedule_change_refund_policy: "full_only" }
        ).value
        Catalog::ProductPrice.create!(
          event_product: draft,
          type: "base",
          currency: "ETB",
          amount_minor: 1_000,
          active_from: 1.hour.ago
        )
        date_one = Events::EventDate.create!(event: @event, starts_at: 1.day.from_now,
                                             ends_at: 1.day.from_now + 4.hours)
        date_two = Events::EventDate.create!(event: @event, starts_at: 2.days.from_now,
                                             ends_at: 2.days.from_now + 4.hours)
        draft.product_accesses.create!(event_date: date_one, type: "venue")
        draft.product_accesses.create!(event_date: date_two, type: "venue")

        result = Activate.call(product: draft, actor: @actor)

        assert result.success?, result.error&.message
        assert_equal "active", draft.reload.status
      end

      private

      def create_draft(event:, name:, idempotency_key: nil, product_attributes: {}, price_attributes: nil)
        CreateDraft.call(
          event:,
          actor: @actor,
          product_attributes: {
            name:,
            type: "merchandise"
          }.merge(product_attributes),
          price_attributes:,
          inventory_configuration: { mode: "unlimited" },
          idempotency_key:
        )
      end
    end
  end
end
