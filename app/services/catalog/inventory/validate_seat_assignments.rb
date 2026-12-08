# frozen_string_literal: true

module Catalog
  module Inventory
    class ValidateSeatAssignments < Core::BaseService
      UUID_PATTERN = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

      def initialize(product:, line:, seat_assignments:)
        @product = product
        @line = line
        @raw_assignments = Array(seat_assignments)
      end

      def call
        assigned_date_ids = assigned_date_ids_for_product

        return success([]) if assigned_date_ids.empty? && @raw_assignments.empty?
        return failure(seat_selection_not_allowed) if assigned_date_ids.empty?
        return failure(seat_selection_required) if @raw_assignments.empty?

        assignments = normalize_assignments
        return failure(seat_selection_invalid) unless assignments
        if assignments.any? do |assignment|
             @line.venue_event_date_ids.include?(assignment.event_date_id) &&
               !assigned_date_ids.include?(assignment.event_date_id)
           end
          return failure(seat_selection_not_allowed)
        end
        return failure(seat_selection_invalid) unless valid_coordinates?(assignments, assigned_date_ids)

        success(assignments.sort_by do |assignment|
          [ assignment.event_date_id, assignment.package_unit_number, assignment.admission_position ]
        end)
      end

      private

      def assigned_date_ids_for_product
        accesses = if @product.association(:product_accesses).loaded?
          @product.product_accesses
        else
          Catalog::ProductAccess.where(event_product_id: @product.id)
        end
        accesses.filter_map do |access|
          access.event_date_id.to_s if access.type == "venue" && access.seating_mode == "assigned_seating" &&
            @line.venue_event_date_ids.include?(access.event_date_id.to_s)
        end.uniq.sort
      end

      SeatAssignment = Data.define(:event_date_id, :package_unit_number, :admission_position, :seat_id)

      def normalize_assignments
        @raw_assignments.map do |raw|
          attributes = raw.respond_to?(:to_h) ? raw.to_h.symbolize_keys : nil
          return unless attributes&.keys&.sort == %i[admission_position event_date_id package_unit_number seat_id]

          event_date_id = attributes[:event_date_id].to_s.downcase
          seat_id = attributes[:seat_id].to_s.downcase
          package_unit_number = attributes[:package_unit_number]
          admission_position = attributes[:admission_position]
          return unless event_date_id.match?(UUID_PATTERN) && seat_id.match?(UUID_PATTERN) &&
            package_unit_number.is_a?(Integer) && package_unit_number.positive? &&
            admission_position.is_a?(Integer) && admission_position.positive?

          SeatAssignment.new(event_date_id:, package_unit_number:, admission_position:, seat_id:)
        end
      rescue NoMethodError, TypeError
        nil
      end

      def valid_coordinates?(assignments, assigned_date_ids)
        expected = assigned_date_ids.flat_map do |date_id|
          (1..@line.package_quantity).flat_map do |unit_number|
            (1..@line.admissions_per_unit).map do |admission_position|
              [ date_id, unit_number, admission_position ]
            end
          end
        end
        actual = assignments.map do |assignment|
          [ assignment.event_date_id, assignment.package_unit_number, assignment.admission_position ]
        end

        actual.uniq.length == actual.length && assignments.map(&:seat_id).uniq.length == assignments.length &&
          (actual - expected).empty? && (expected - actual).empty?
      end

      def seat_selection_required
        business_error(:seat_selection_required)
      end

      def seat_selection_not_allowed
        business_error(:seat_selection_not_allowed)
      end

      def seat_selection_invalid
        business_error(:seat_selection_invalid)
      end

      def business_error(key)
        Core::BusinessError.new(
          I18n.t("catalog.inventory.errors.#{key}"),
          code: key.to_s,
          status: :unprocessable_entity
        )
      end
    end
  end
end
