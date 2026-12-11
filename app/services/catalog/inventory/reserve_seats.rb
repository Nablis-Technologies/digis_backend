# frozen_string_literal: true

require "digest"
require "json"

module Catalog
  module Inventory
    class ReserveSeats < Core::BaseService
      Assignment = Data.define(:event_date_id, :package_unit_number, :admission_position, :seat_id)
      UUID_PATTERN = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
      POSTGRES_TIMESTAMP_FRACTIONAL_DIGITS = 6

      def initialize(reservation_group_id:, order_item:, event_date_id:, seat_assignments:, expires_at:)
        @reservation_group_id = reservation_group_id.to_s
        @order_item = order_item
        @event_date_id = event_date_id.to_s
        @raw_seat_assignments = Array(seat_assignments)
        @expires_at = expires_at&.to_time&.floor(POSTGRES_TIMESTAMP_FRACTIONAL_DIGITS)&.utc
      end

      def call
        @assignments = normalize_assignments
        return failure(selection_invalid) unless @assignments
        return failure(reservation_invalid) unless valid_request_shape?

        ActiveRecord::Base.transaction do
          Events::EventDateSeatMap.lock_inventory!([ @event_date_id ])
          ReservationGroupLock.acquire!(@reservation_group_id, event_date_ids: [ @event_date_id ])

          existing = Catalog::EventSeatReservation.by_group(@reservation_group_id)
            .where(event_date_id: @event_date_id).order(:id).lock.to_a
          fingerprint = request_fingerprint
          return replay(existing, fingerprint) if existing.any?

          order = Orders::Order.lock.find_by(id: @order_item.order_id)
          return failure(reservation_invalid) unless order&.draft? && order.expires_at == @expires_at

          date = Events::EventDate.lock.find_by(id: @event_date_id, event_id: order.event_id)
          return failure(map_unavailable) unless date&.venue_id

          map = Events::EventDateSeatMap.active.includes(:venue_seat_map_revision)
            .lock.find_by(event_date_id: date.id)
          return failure(map_unavailable) unless map&.venue_seat_map_revision&.published?

          access = Catalog::ProductAccess.joins(:event_product).where(
            event_product_id: @order_item.event_product_id,
            event_date_id: date.id,
            type: "venue",
            seating_mode: "assigned_seating",
            catalog_event_products: { status: "active", type: "ticket" }
          ).order(:id).lock.first
          return failure(product_access_unavailable) unless access

          seat_ids = @assignments.map(&:seat_id)
          seats = Events::EventSeat.where(event_date_seat_map_id: map.id, id: seat_ids).order(:id).lock.to_a
          return failure(seat_unavailable) unless seats.size == seat_ids.size

          error = validate_seats(seats, access)
          return failure(error) if error

          map.freeze_inventory!(at: Time.current) if map.seat_inventory_frozen_at.nil?
          rows = reservation_rows(access, fingerprint)
          Catalog::EventSeatReservation.insert_all!(rows)
          success(Catalog::EventSeatReservation.by_group(@reservation_group_id)
            .where(event_date_id: @event_date_id).order(:event_seat_id).to_a)
        end
      rescue ActiveRecord::RecordNotUnique
        failure(seat_unavailable)
      rescue ActiveRecord::RecordInvalid => error
        failure(reservation_invalid(error.record))
    end

      private

      def normalize_assignments
        return if @raw_seat_assignments.empty?

        @raw_seat_assignments.map do |raw|
          attributes = raw.respond_to?(:to_h) ? raw.to_h.symbolize_keys : nil
          return unless attributes&.keys&.sort == %i[admission_position event_date_id package_unit_number seat_id]

          assignment = Assignment.new(
            event_date_id: attributes[:event_date_id].to_s.downcase,
            package_unit_number: attributes[:package_unit_number],
            admission_position: attributes[:admission_position],
            seat_id: attributes[:seat_id].to_s.downcase
          )
          return unless assignment.event_date_id == @event_date_id && assignment.event_date_id.match?(UUID_PATTERN) &&
            assignment.seat_id.match?(UUID_PATTERN) && assignment.package_unit_number.is_a?(Integer) &&
            assignment.package_unit_number.positive? && assignment.admission_position.is_a?(Integer) &&
            assignment.admission_position.positive?

          assignment
        end.sort_by { |assignment| [ assignment.seat_id, assignment.package_unit_number, assignment.admission_position ] }
      rescue NoMethodError, TypeError
        nil
      end

      def valid_request_shape?
        return false unless @order_item.is_a?(Orders::OrderItem) && @order_item.persisted?
        return false unless @reservation_group_id == @order_item.id.to_s &&
          @order_item.type_snapshot == "ticket" && @order_item.fulfillment_status == "pending"
        return false unless @expires_at && @expires_at > Time.current

        assignments_cover_order_slots?
      end

      def assignments_cover_order_slots?
        admissions_per_unit = @order_item.admissions_per_unit_snapshot
        return false unless admissions_per_unit.is_a?(Integer) && admissions_per_unit.positive?

        expected = @order_item.quantity * admissions_per_unit
        slots = @assignments.map { |assignment| [ assignment.package_unit_number, assignment.admission_position ] }
        slots.uniq.length == slots.length && slots.length == expected &&
          @assignments.map(&:seat_id).uniq.length == expected &&
          @assignments.all? do |assignment|
            assignment.package_unit_number.between?(1, @order_item.quantity) &&
              assignment.admission_position.between?(1, admissions_per_unit)
          end
      end

      def replay(existing, fingerprint)
        expected_ids = @assignments.map(&:seat_id).sort
        existing_ids = existing.map(&:event_seat_id).map(&:to_s).sort
        if existing.length == @assignments.length && existing.all? { |reservation| reservation.request_fingerprint == fingerprint } &&
           existing_ids == expected_ids
          success(existing)
        else
          failure(reservation_conflict)
        end
      end

      def validate_seats(seats, access)
        seats_by_id = seats.index_by { |seat| seat.id.to_s }
        mapping_keys = Catalog::SeatSectionProduct.where(product_access_id: access.id).pluck(:section_key)
        return seat_unavailable unless mapping_keys.any?

        active_reservations = Catalog::EventSeatReservation.active.where(event_seat_id: seats.map(&:id))
          .pluck(:event_seat_id).map(&:to_s).to_set

        unavailable = @assignments.any? do |assignment|
          seat = seats_by_id.fetch(assignment.seat_id)
          seat.status != "available" || !mapping_keys.include?(seat.section_key) ||
            active_reservations.include?(seat.id.to_s)
        end
        unavailable ? seat_unavailable : nil
      end

      def reservation_rows(access, fingerprint)
        now = Time.current
        @assignments.map do |assignment|
          {
            reservation_group_id: @reservation_group_id,
            order_item_id: @order_item.id,
            event_date_id: @event_date_id,
            event_seat_id: assignment.seat_id,
            product_access_id: access.id,
            package_unit_number: assignment.package_unit_number,
            admission_position: assignment.admission_position,
            status: "held",
            expires_at: @expires_at,
            request_fingerprint: fingerprint,
            created_at: now,
            updated_at: now
          }
        end
      end

      def request_fingerprint
        payload = {
          reservation_group_id: @reservation_group_id,
          order_item_id: @order_item.id,
          event_date_id: @event_date_id,
          product_id: @order_item.event_product_id,
          expires_at: @expires_at.iso8601(6),
          seat_assignments: @assignments.map do |assignment|
            {
              event_date_id: assignment.event_date_id,
              package_unit_number: assignment.package_unit_number,
              admission_position: assignment.admission_position,
              seat_id: assignment.seat_id
            }
          end
        }
        Digest::SHA256.hexdigest(JSON.generate(canonical(payload)))
      end

      def canonical(value)
        case value
        when Hash then value.stringify_keys.sort.to_h { |key, nested| [ key, canonical(nested) ] }
        when Array then value.map { |nested| canonical(nested) }
        else value
        end
      end

      def seat_unavailable
        business_error(:seat_unavailable, :conflict)
      end

      def reservation_conflict
        business_error(:seat_reservation_conflict, :conflict)
      end

      def map_unavailable
        business_error(:seat_map_unavailable, :conflict)
      end

      def product_access_unavailable
        business_error(:seat_product_access_unavailable, :conflict)
      end

      def selection_invalid
        business_error(:seat_selection_invalid, :unprocessable_entity)
      end

      def reservation_invalid(record = nil)
        Core::BusinessError.new(
          I18n.t("catalog.inventory.errors.seat_reservation_invalid"),
          code: "seat_reservation_invalid",
          status: :unprocessable_entity,
          errors: record&.errors&.to_hash
        )
      end

      def business_error(key, status)
        Core::BusinessError.new(
          I18n.t("catalog.inventory.errors.#{key}"),
          code: key.to_s,
          status:
        )
      end
    end
  end
end
