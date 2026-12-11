# frozen_string_literal: true

module Catalog
  class SeatSectionEligibility < Core::BaseService
    class EligibilityError < Core::Error
      attr_reader :code

      def initialize(code, message)
        @code = code
        super(message)
      end
    end

    def initialize(event_date:, mappings:, section_keys: nil, seating_modes: {})
      @event_date = event_date
      @mappings = Array(mappings)
      @section_keys = section_keys&.map(&:to_s)&.to_set
      @seating_modes = seating_modes.stringify_keys
    end

    def call
      return invalid(:event_date_required) if @event_date.blank? || @event_date.id.blank?
      return invalid(:mapping_invalid) unless @mappings.all? { |mapping| mapping.is_a?(Catalog::SeatSectionProduct) }

      accesses = Catalog::ProductAccess.includes(:event_product).where(id: @mappings.map(&:product_access_id)).index_by(&:id)
      sections = @section_keys || Events::EventSeat.joins(:event_date_seat_map).where(
        events_event_date_seat_maps: { event_date_id: @event_date.id, status: "active" }
      ).distinct.pluck(:section_key).to_set
      seen = Set.new

      @mappings.each do |mapping|
        access = accesses[mapping.product_access_id]
        return invalid(:mapping_invalid) unless access && access.event_date_id == @event_date.id &&
          access.venue? && seating_mode_for(access) == "assigned_seating" && access.event_product.ticket? &&
          access.event_product.status != "retired" &&
          sections.include?(mapping.section_key) &&
          seen.add?([ access.id, mapping.section_key ])
      end
      @mappings.group_by(&:section_key).each_value do |mappings|
        mappings.combination(2) do |first, second|
          first_access = accesses.fetch(first.product_access_id)
          second_access = accesses.fetch(second.product_access_id)
          next if first_access.event_product_id == second_access.event_product_id
          next unless overlapping?(first_access.event_product, second_access.event_product)

          return failure(EligibilityError.new(
            "seat_product_eligibility_overlap",
            I18n.t("catalog.seat_section_eligibility.errors.product_window_overlap")
          ))
        end
      end
      success(@mappings.sort_by { |mapping| [ mapping.section_key, mapping.product_access_id.to_s ] })
    end

    private

    def seating_mode_for(access)
      @seating_modes.fetch(access.id.to_s, access.seating_mode)
    end

    def overlapping?(first, second)
      (first.sales_end_at.nil? || second.sales_start_at.nil? || first.sales_end_at > second.sales_start_at) &&
        (second.sales_end_at.nil? || first.sales_start_at.nil? || second.sales_end_at > first.sales_start_at)
    end

    def invalid(key)
      failure(EligibilityError.new(
        "invalid_seat_product_eligibility",
        I18n.t("catalog.seat_section_eligibility.errors.#{key}")
      ))
    end
  end
end
