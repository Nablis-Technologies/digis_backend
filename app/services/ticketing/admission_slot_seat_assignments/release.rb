# frozen_string_literal: true

module Ticketing
  module AdmissionSlotSeatAssignments
    class Release < Core::BaseService
      def initialize(refund_item: nil, gift_purchase: nil, at: Time.current)
        @refund_item_id = refund_item&.id
        @gift_purchase_id = gift_purchase&.id
        @at = at.to_time.utc
        @invalid_source = @refund_item_id.present? == @gift_purchase_id.present?
      rescue ArgumentError, NoMethodError
        @initialization_error = true
      end

      def call
        return failure(error(:invalid_release_source)) if @initialization_error || @invalid_source

        outcome = nil
        ActiveRecord::Base.transaction do
          source = load_source
          unless source.is_a?(Hash)
            outcome = failure(error(:seat_assignment_not_releasable))
            raise ActiveRecord::Rollback
          end

          item = source.fetch(:order_item)
          ticket = source.fetch(:ticket)
          if ticket.nil?
            outcome = release_unissued_seat_reservations(item:)
            raise ActiveRecord::Rollback if outcome.failure?

            next
          end
          assignments = assignments_for(ticket:, event_date_id: source[:event_date_id])
          if assignments.empty?
            outcome = success([])
            next
          end

          inventory = Catalog::Inventory::ReleaseSeats.call(
            reservation_group_id: item.id,
            reservation_ids: assignments.map(&:event_seat_reservation_id),
            include_committed: true,
            at: @at
          )
          if inventory.failure?
            outcome = failure(inventory.error)
            raise ActiveRecord::Rollback
          end

          assignment_ids = assignments.map(&:id)
          release_attributes = {
            status: "released",
            released_at: @at,
            release_refund_item_id: source[:refund_item]&.id,
            release_reason: source.fetch(:release_reason),
            updated_at: @at
          }
          updated_count = Ticketing::AdmissionSlotSeatAssignment.where(
            id: assignment_ids, status: "assigned"
          ).update_all(release_attributes)
          rows = Ticketing::AdmissionSlotSeatAssignment.where(id: assignment_ids).order(:id).to_a
          if updated_count != assignment_ids.length && !rows.all? { |row| same_release?(row, release_attributes) }
            outcome = failure(error(:assignment_release_failed))
            raise ActiveRecord::Rollback
          end
          outcome = success(rows)
        end
        outcome || success([])
      rescue ActiveRecord::RecordNotFound
        failure(error(:invalid_release_source, status: :not_found))
      rescue ActiveRecord::RecordInvalid => exception
        failure(error(:assignment_release_failed, errors: exception.record.errors.to_hash))
      end

      private

      def load_source
        return refund_source if @refund_item_id

        gift_expiry_source
      end

      def refund_source
        item = Orders::RefundItem.includes(refund: [ :payment, :event_cancellation ], order_item: :order)
          .lock.find(@refund_item_id)
        refund = Orders::Refund.lock.find(item.refund_id)
        order_item = Orders::OrderItem.lock.find(item.order_item_id)
        return :not_releasable unless refund.status == "succeeded"

        ticket = if item.ticket_id
          Ticketing::Ticket.includes(:current_credential_generation, :admission_slots).lock.find(item.ticket_id)
        end
        return :not_releasable if ticket.nil? && !unissued_cancellation_refund?(refund, item, order_item)
        if ticket
          return :not_releasable unless ticket.order_item_id == order_item.id &&
            refund_reached_terminal_access?(ticket, item)
        end

        { refund_item: item, order_item:, ticket:, event_date_id: item.event_date_id, release_reason: "item_refunded" }
      end

      def gift_expiry_source
        gift = Orders::GiftPurchase.includes(order_item: :order).lock.find(@gift_purchase_id)
        return :not_releasable unless gift.status == "expired" && gift.expired_at.present? && gift.expired_at <= @at

        order_item = Orders::OrderItem.lock.find(gift.order_item_id)
        ticket = Ticketing::Ticket.includes(:current_credential_generation, :admission_slots)
          .lock.find_by(order_item_id: order_item.id, unit_number: 1)
        return unless ticket&.status == "void" && ticket.package_dead?

        { gift_purchase: gift, order_item:, ticket:, release_reason: "gift_expired" }
      end

      def refund_reached_terminal_access?(ticket, item)
        return ticket.status == "refunded" if item.event_date_id.blank? || ticket.status == "refunded"

        excluded_dates = Array(ticket.current_credential_generation&.excluded_event_date_ids).map(&:to_s)
        excluded_dates.include?(item.event_date_id.to_s)
      end

      def unissued_cancellation_refund?(refund, item, order_item)
        refund.event_cancellation_id.present? && item.event_date_id.nil? &&
          !Ticketing::Ticket.where(order_item_id: order_item.id).exists?
      end

      def release_unissued_seat_reservations(item:)
        reservation_ids = Catalog::EventSeatReservation.by_group(item.id)
          .where(status: Catalog::EventSeatReservation::ACTIVE_STATUSES).order(:id).pluck(:id)
        return success([]) if reservation_ids.empty?

        Catalog::Inventory::ReleaseSeats.call(
          reservation_group_id: item.id,
          reservation_ids:,
          include_committed: true,
          at: @at
        )
      end

      def assignments_for(ticket:, event_date_id: nil)
        scope = Ticketing::AdmissionSlotSeatAssignment.joins(:admission_slot)
          .where(ticketing_admission_slots: { ticket_id: ticket.id }, status: "assigned")
        scope = scope.where(event_date_id:) if event_date_id.present?
        scope.includes(:event_seat_reservation).order(:event_date_id, :admission_slot_id).to_a
      end

      def same_release?(assignment, attributes)
        assignment.released? && assignment.release_refund_item_id == attributes[:release_refund_item_id] &&
          assignment.release_reason == attributes.fetch(:release_reason)
      end

      def error(key, status: :conflict, errors: nil)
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
