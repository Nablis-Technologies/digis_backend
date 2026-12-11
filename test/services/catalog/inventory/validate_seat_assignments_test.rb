# frozen_string_literal: true

require "test_helper"

module Catalog
  module Inventory
    class ValidateSeatAssignmentsTest < ActiveSupport::TestCase
      setup do
        @event = events_events(:ready_listing)
        @date_one = create_date(2.days.from_now)
        @date_two = create_date(3.days.from_now)
        publish_map(@date_one)
        @product = Catalog::Products::CreateDraft.call(
          event: @event, actor: core_users(:super_admin),
          product_attributes: { name: "Mixed seating #{SecureRandom.hex(3)}", type: "ticket" },
          ticket_type_attributes: { audience: "public", approval_mode: "automatic", date_selection: "fixed",
                                    admissions_per_unit: 2 },
          inventory_configuration: { mode: "unlimited" }
        ).value
        @product.product_accesses.create!(event_date: @date_one, type: "venue", seating_mode: "assigned_seating")
        @product.product_accesses.create!(event_date: @date_two, type: "venue", seating_mode: "general_admission")
        @line = ProductLine.call(product: @product, package_quantity: 2)
      end

      test "requires one seat for each package admission on every assigned date" do
        result = validate(assignments: assignments_for(@date_one, 4))

        assert result.success?, result.error&.message
        assert_equal 4, result.value.length
      end

      test "rejects a missing seat for an assigned admission slot" do
        result = validate(assignments: assignments_for(@date_one, 3))

        assert result.failure?
        assert_equal "seat_selection_invalid", result.error.code
      end

      test "mixed GA and assigned dates require seats only on the assigned date" do
        assignments = assignments_for(@date_one, 4)

        result = validate(assignments:)

        assert result.success?, result.error&.message
        assert_equal [ @date_one.id.to_s ], result.value.map(&:event_date_id).uniq
        assert_not_includes result.value.map(&:event_date_id), @date_two.id.to_s
      end

      test "rejects seats on a GA date or repeated seat IDs" do
        ga_assignment = [ seat_assignment(@date_two, package_unit_number: 1, admission_position: 1) ]
        duplicate_seat_id = SecureRandom.uuid
        duplicate = [
          seat_assignment(@date_one, package_unit_number: 1, admission_position: 1, seat_id: duplicate_seat_id),
          seat_assignment(@date_one, package_unit_number: 1, admission_position: 2, seat_id: duplicate_seat_id),
          *assignments_for(@date_one, 4).drop(2)
        ]

        ga_result = validate(assignments: ga_assignment)
        duplicate_result = validate(assignments: duplicate)

        assert_equal "seat_selection_not_allowed", ga_result.error.code
        assert_equal "seat_selection_invalid", duplicate_result.error.code
      end

      private

      def create_date(starts_at)
        @event.event_dates.create!(
          starts_at:, ends_at: starts_at + 2.hours, status: "scheduled", venue: events_venues(:main_hall)
        )
      end

      def publish_map(date)
        revision = Events::VenueSeatMapRevision.create!(
          venue: events_venues(:main_hall),
          version: Events::VenueSeatMapRevision.where(venue: events_venues(:main_hall)).maximum(:version).to_i + 1,
          status: "published", published_at: Time.current,
          geometry: { "shapes" => [], "sections" => [ { "key" => "main", "label" => "Main" } ], "seats" => [] }
        )
        Events::EventDateSeatMap.replace_snapshot!(event_date: date, revision:)
      end

      def validate(assignments:)
        ValidateSeatAssignments.call(product: @product, line: @line, seat_assignments: assignments)
      end

      def assignments_for(date, count)
        count.times.map do |index|
          seat_assignment(
            date,
            package_unit_number: index / 2 + 1,
            admission_position: index % 2 + 1
          )
        end
      end

      def seat_assignment(date, package_unit_number:, admission_position:, seat_id: SecureRandom.uuid)
        Orders::AdmissionSelectionEnvelope::SeatAssignment.new(
          event_date_id: date.id.to_s,
          package_unit_number:,
          admission_position:,
          seat_id:
        )
      end
    end
  end
end
