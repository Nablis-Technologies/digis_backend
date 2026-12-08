# frozen_string_literal: true

require "json"

module Catalog
  module EventSeatOperations
    class SetStatus < Core::BaseService
      STATUSES = %w[available blocked].freeze
      MAX_REASON_LENGTH = 500

      def initialize(seat:, status:, actor:, reason:, idempotency_key:)
        @seat_id = seat&.id
        @status = status.to_s
        @actor = actor
        @reason = reason.to_s.strip
        @raw_idempotency_key = idempotency_key
      end

      def call
        return failure(invalid_status) unless STATUSES.include?(@status)
        return failure(invalid_reason) unless @reason.present? && @reason.length <= MAX_REASON_LENGTH

        @idempotency_key = Core::IdempotencyKey.new(@raw_idempotency_key)
        return failure(not_found) if @seat_id.blank?

        ActiveRecord::Base.transaction do
          event_date_id = Events::EventDateSeatMap.joins(:event_seats)
            .where(events_event_seats: { id: @seat_id }).pick(:event_date_id)
          return failure(not_found) unless event_date_id

          date = Events::EventDate.includes(:event).find_by(id: event_date_id)
          return failure(not_found) unless date
          return failure(unauthorized) unless Events::AuthorizationResolver.can_manage_catalog?(@actor, date.event)

          Events::EventDateSeatMap.lock_inventory!([ event_date_id ])
          map = Events::EventDateSeatMap.active.lock.find_by(event_date_id:)
          return failure(not_found) unless map
          seat = Events::EventSeat.where(event_date_seat_map_id: map.id).lock.find_by(id: @seat_id)
          return failure(not_found) unless seat

          fingerprint = request_fingerprint(event_date_id:)
          key = audit_key
          replay = replay_result(key:, fingerprint:, seat:)
          return replay if replay

          return failure(seat_has_active_reservation) if
            Catalog::EventSeatReservation.active.exists?(event_seat_id: seat.id)

          previous_status = seat.status
          seat.update!(status: @status)
          record_audit!(seat:, event_date_id:, key:, fingerprint:, previous_status:)
          success(seat)
        end
      rescue ArgumentError
        failure(invalid_idempotency_key)
      rescue Core::Audit::Record::ReplayConflict
        failure(idempotency_conflict)
      rescue ActiveRecord::RecordInvalid => error
        failure(Core::BusinessError.new(
          I18n.t("catalog.event_seat_operation.errors.invalid"),
          code: "invalid_event_seat_status",
          status: :unprocessable_entity,
          errors: error.record.errors.to_hash
        ))
      rescue ActiveRecord::RecordNotUnique
        failure(idempotency_conflict)
      end

      private

      def request_fingerprint(event_date_id:)
        Core::KeyedDigest.digest(
          namespace: "catalog/event-seat/status/request",
          value: JSON.generate(
            event_seat_id: @seat_id,
            event_date_id:,
            status: @status,
            actor_id: @actor.id,
            reason: @reason
          )
        )
      end

      def audit_key
        "catalog-event-seat-status-#{@seat_id}-#{@idempotency_key.digest}"
      end

      def replay_result(key:, fingerprint:, seat:)
        audit = Core::AuditLog.find_by(audit_key: key)
        return unless audit

        metadata = audit.metadata.deep_stringify_keys
        return failure(idempotency_conflict) unless metadata["request_fingerprint"] == fingerprint &&
          audit.auditable_type == "Events::EventSeat" && audit.auditable_id == seat.id

        success(seat)
      end

      def record_audit!(seat:, event_date_id:, key:, fingerprint:, previous_status:)
        result = Core::Audit::Record.call(
          audit_key: key,
          action: "catalog.event_seat.status_changed",
          auditable_type: "Events::EventSeat",
          auditable_id: seat.id,
          actor_type: @actor.class.name,
          actor_id: @actor.id,
          audited_changes: { status: [ previous_status, seat.status ] },
          metadata: { request_fingerprint: fingerprint, event_date_id:, reason: @reason }
        )
        raise result.error if result.failure?
      end

      def invalid_status
        business_error(:invalid_status, :unprocessable_entity)
      end

      def invalid_reason
        business_error(:seat_status_reason_required, :unprocessable_entity)
      end

      def unauthorized
        business_error(:unauthorized, :forbidden)
      end

      def not_found
        business_error(:seat_not_found, :not_found)
      end

      def seat_has_active_reservation
        business_error(:seat_has_active_reservation, :conflict)
      end

      def invalid_idempotency_key
        business_error(:invalid_idempotency_key, :bad_request)
      end

      def idempotency_conflict
        business_error(:idempotency_conflict, :conflict)
      end

      def business_error(key, status)
        Core::BusinessError.new(
          I18n.t("catalog.event_seat_operation.errors.#{key}"),
          code: key.to_s,
          status:
        )
      end
    end
  end
end
