# frozen_string_literal: true

module Ticketing
  module AdmissionSlotSeatAssignments
    class Assign < Core::BaseService
      def initialize(ticket:, order_item:, unit_number:, at: Time.current)
        @ticket_id = ticket&.id
        @order_item_id = order_item&.id
        @unit_number = Integer(unit_number)
        @at = at.to_time.utc
      rescue ArgumentError, TypeError, NoMethodError
        @initialization_error = true
      end

      def call
        return failure(error(:invalid_source)) if @initialization_error || @ticket_id.blank? || @order_item_id.blank?

        outcome = nil
        ActiveRecord::Base.transaction do
          ticket = Ticketing::Ticket.includes(admission_slots: :ticket).lock.find(@ticket_id)
          item = Orders::OrderItem.includes(
            :order, :registration, :event_seat_reservations, event_product: :product_accesses
          ).lock.find(@order_item_id)
          unless ticket.order_item_id == item.id && ticket.unit_number == @unit_number &&
              item.fulfilled? && item.order.status == "fulfilled"
            outcome = failure(error(:invalid_source))
            raise ActiveRecord::Rollback
          end

          reservations = reservations_for_group(item.id)
          if reservations.empty?
            if assigned_seating_access?(item)
              outcome = failure(error(:reservation_set_incomplete))
              raise ActiveRecord::Rollback
            end

            outcome = success([])
            next
          end

          lock_inventory!(item.id)
          reservations = reservations_for_group(item.id, lock: true)
          unless reservations.all? { |reservation| reservation.status.in?(%w[committed released]) }
            outcome = failure(error(:seat_reservation_not_committed, status: :conflict))
            raise ActiveRecord::Rollback
          end
          reservations = reservations.select { |reservation| reservation.package_unit_number == @unit_number }
          unless complete_reservation_matrix?(ticket:, reservations:)
            outcome = failure(error(:reservation_set_incomplete))
            raise ActiveRecord::Rollback
          end

          assignments = persist_assignments!(ticket:, reservations:)
          outcome = assignments.success? ? success(assignments.value) : assignments
          raise ActiveRecord::Rollback if outcome.failure?
        end
        outcome
      rescue ActiveRecord::RecordNotFound
        failure(error(:invalid_source, status: :not_found))
      rescue ActiveRecord::RecordInvalid => exception
        failure(error(:assignment_invalid, errors: exception.record.errors.to_hash))
      rescue ActiveRecord::RecordNotUnique
        failure(error(:assignment_conflict, status: :conflict))
      end

      private

      def reservations_for_group(order_item_id, lock: false)
        scope = Catalog::EventSeatReservation.by_group(order_item_id)
          .where(order_item_id:)
          .includes(:event_date, :product_access, event_seat: :event_date_seat_map)
          .order(:event_date_id, :admission_position, :event_seat_id)
        scope = scope.lock if lock
        scope.to_a
      end

      def lock_inventory!(order_item_id)
        event_date_ids = Catalog::Inventory::SeatReservationLock.acquire!(order_item_id)
        Catalog::Inventory::ReservationGroupLock.acquire!(order_item_id, event_date_ids:)
      end

      def expected_positions(ticket)
        ticket.admission_slots.map(&:position).sort
      end

      def assigned_seating_access?(item)
        accesses = item.event_product.product_accesses
        selected_date_id = item.registration&.selected_event_date_id
        accesses = accesses.select { |access| access.event_date_id.to_s == selected_date_id.to_s } if selected_date_id.present?
        accesses.any? do |access|
          access.type == "venue" && access.seating_mode == "assigned_seating"
        end
      end

      def complete_reservation_matrix?(ticket:, reservations:)
        grouped = reservations.group_by(&:event_date_id)
        return false if grouped.empty?

        expected = expected_positions(ticket)

        grouped.values.all? { |rows| rows.map(&:admission_position).sort == expected }
      end

      def persist_assignments!(ticket:, reservations:)
        reservation_ids = reservations.map(&:id)
        existing = Ticketing::AdmissionSlotSeatAssignment.where(
          event_seat_reservation_id: reservation_ids
        ).lock.index_by(&:event_seat_reservation_id)
        slots_by_position = ticket.admission_slots.index_by(&:position)
        rows = reservations.map do |reservation|
          slot = slots_by_position[reservation.admission_position]
          return failure(error(:reservation_set_incomplete)) unless slot

          assignment = existing[reservation.id]
          if assignment
            expected_status = reservation.committed? ? "assigned" : "released"
            return failure(error(:assignment_conflict, status: :conflict)) unless
              assignment.admission_slot_id == slot.id && assignment.event_date_id == reservation.event_date_id &&
              assignment.event_seat_id == reservation.event_seat_id && assignment.status == expected_status

            assignment
          elsif reservation.released?
            return failure(error(:reservation_set_incomplete))
          else
            Ticketing::AdmissionSlotSeatAssignment.create!(
              admission_slot: slot,
              event_date: reservation.event_date,
              event_seat: reservation.event_seat,
              event_seat_reservation: reservation,
              status: "assigned",
              assigned_at: @at
            )
          end
        end
        success(rows)
      end

      def error(key, status: :unprocessable_entity, errors: nil)
        Core::BusinessError.new(
          I18n.t("ticketing.admission_slot_seat_assignments.errors.#{key}"),
          code: key.to_s,
          status:,
          errors:
        )
      end
    end
  end
end
