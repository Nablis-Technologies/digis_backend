# frozen_string_literal: true

require "test_helper"

module Catalog
  module EventDateSeatings
    class ConfigureTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @date = @event.event_dates.create!(
          starts_at: 2.days.from_now, ends_at: 2.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        @actor = core_users(:core_admin)
        @product_access = create_ticket_access("Main admission")
        @revision = create_revision(version: 1, seat_label: "1")
      end

      test "snapshots a published revision and configures an assigned ticket product" do
        result = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.success?, result.error&.message
        map = Events::EventDateSeatMap.active.find_by!(event_date: @date)
        assert_equal @revision.id, map.venue_seat_map_revision_id
        assert_equal [ "seat-1" ], map.event_seats.pluck(:seat_key)
        assert_equal "assigned_seating", @product_access.reload.seating_mode
        assert_equal [ "main" ], @product_access.seat_section_products.order(:section_key).pluck(:section_key)
        assert_equal "catalog.event_date_seating.configured", Core::AuditLog.where(
          auditable_type: "Events::EventDate", auditable_id: @date.id
        ).pick(:action)
      end

      test "published venue revisions can be reused on another date at the same venue" do
        other_date = @event.event_dates.create!(
          starts_at: 3.days.from_now, ends_at: 3.days.from_now + 2.hours,
          status: "scheduled", venue: events_venues(:main_hall)
        )
        other_access = Catalog::ProductAccess.create!(
          event_product: @product_access.event_product, event_date: other_date, type: "venue"
        )

        result = Configure.call(
          event_date: other_date, revision: @revision,
          product_modes: [ mode(other_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.success?, result.error&.message
        assert_equal @revision.id, result.value.seat_map.venue_seat_map_revision_id
        assert_equal [ "seat-1" ], result.value.seat_map.event_seats.pluck(:seat_key)
      end

      test "replaces the active snapshot in place before the first hold" do
        first = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )
        assert first.success?, first.error&.message
        map_id = Events::EventDateSeatMap.active.find_by!(event_date: @date).id
        replacement = create_revision(version: 2, seat_label: "2")

        result = Configure.call(
          event_date: @date, revision: replacement,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.success?, result.error&.message
        map = Events::EventDateSeatMap.find(map_id)
        assert_equal replacement.id, map.venue_seat_map_revision_id
        assert_equal [ "2" ], map.event_seats.pluck(:seat_label)
        assert_equal map_id, result.value.seat_map.id
      end

      test "archives the map when all products return to general admission before a hold" do
        configured = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )
        assert configured.success?, configured.error&.message
        map = Events::EventDateSeatMap.active.find_by!(event_date: @date)

        result = Configure.call(
          event_date: @date, revision: nil,
          product_modes: [ mode(@product_access, "general_admission", []) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.success?, result.error&.message
        assert_equal "general_admission", @product_access.reload.seating_mode
        assert_equal "archived", map.reload.status
        assert_not Catalog::SeatSectionProduct.exists?(product_access_id: @product_access.id)
        assert_nil result.value.seat_map
      end

      test "rejects incomplete product mode sets without changing configuration" do
        second_access = create_ticket_access("VIP admission")
        result = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "product_mode_set_incomplete", result.error.code
        assert_equal "general_admission", @product_access.reload.seating_mode
        assert_equal "general_admission", second_access.reload.seating_mode
        assert_not Events::EventDateSeatMap.exists?(event_date_id: @date.id)
      end

      test "rejects overlapping assigned products before writing the snapshot" do
        second_access = create_ticket_access("Second admission")
        result = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [
            mode(@product_access, "assigned_seating", [ "main" ]),
            mode(second_access, "assigned_seating", [ "main" ])
          ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert result.failure?
        assert_equal "seat_product_eligibility_overlap", result.error.code
        assert_not Events::EventDateSeatMap.exists?(event_date_id: @date.id)
        assert_equal "general_admission", @product_access.reload.seating_mode
      end

      test "does not replace a frozen map or disable assigned mode after a hold" do
        initial = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )
        assert initial.success?, initial.error&.message
        map = Events::EventDateSeatMap.active.find_by!(event_date: @date)
        Events::EventDateSeatMap.transaction { map.freeze_inventory!(at: Time.current) }
        replacement = create_revision(version: 2, seat_label: "2")

        replace_result = Configure.call(
          event_date: @date, revision: replacement,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )
        disable_result = Configure.call(
          event_date: @date, revision: nil,
          product_modes: [ mode(@product_access, "general_admission", []) ],
          actor: @actor, idempotency_key: SecureRandom.uuid
        )

        assert_equal "seat_inventory_frozen", replace_result.error.code
        assert_equal "seat_inventory_frozen", disable_result.error.code
        assert_equal @revision.id, map.reload.venue_seat_map_revision_id
        assert_equal "assigned_seating", @product_access.reload.seating_mode
        assert_equal [ "seat-1" ], map.event_seats.pluck(:seat_key)
      end

      test "replaying the same configuration key does not duplicate its audit event" do
        key = SecureRandom.uuid
        operation = -> do
          Configure.call(
            event_date: @date, revision: @revision,
            product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
            actor: @actor, idempotency_key: key
          )
        end

        assert_audit_idempotent(
          operation,
          action: "catalog.event_date_seating.configured",
          auditable_type: "Events::EventDate",
          auditable_id: @date.id
        )
      end

      test "reusing a configuration key with changed content conflicts" do
        key = SecureRandom.uuid
        first = Configure.call(
          event_date: @date, revision: @revision,
          product_modes: [ mode(@product_access, "assigned_seating", [ "main" ]) ],
          actor: @actor, idempotency_key: key
        )
        changed = Configure.call(
          event_date: @date, revision: nil,
          product_modes: [ mode(@product_access, "general_admission", []) ],
          actor: @actor, idempotency_key: key
        )

        assert first.success?, first.error&.message
        assert changed.failure?
        assert_equal "idempotency_conflict", changed.error.code
        assert_equal "assigned_seating", @product_access.reload.seating_mode
      end

      private

      def create_ticket_access(name, start_at: 1.hour.ago, end_at: 4.hours.from_now)
        product = Catalog::Products::CreateDraft.call(
          event: @event, actor: @actor,
          product_attributes: { name: "#{name} #{SecureRandom.hex(3)}", type: "ticket",
                                sales_start_at: start_at, sales_end_at: end_at },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 1 },
          inventory_configuration: { mode: "unlimited" }
        ).value
        Catalog::ProductAccess.create!(event_product: product, event_date: @date, type: "venue")
      end

      def create_revision(version:, seat_label:)
        Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall), version:, status: "published", published_at: Time.current,
          geometry: {
            "shapes" => [],
            "sections" => [ { "key" => "main", "label" => "Main" } ],
            "seats" => [ { "key" => "seat-1", "section_key" => "main", "row" => "A", "label" => seat_label,
                           "x" => 100, "y" => 100 } ]
          }
        )
      end

      def mode(access, seating_mode, section_keys)
        { product_access_id: access.id, seating_mode:, section_keys: }
      end
    end
  end
end
