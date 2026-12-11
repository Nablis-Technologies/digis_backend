# frozen_string_literal: true

module Catalog
  module EventDateSeatings
    module CommandSupport
      private

      def request_digest(event_date_id:, revision_id:, product_modes:)
        digest("catalog/event-date-seating/request", event_date_id:, revision_id:, product_modes:)
      end

      def configuration_digest(revision_id:, product_modes:)
        digest("catalog/event-date-seating/configuration", revision_id:, product_modes:)
      end

      def idempotency_digest
        @idempotency_digest ||= Core::KeyedDigest.digest(
          namespace: "catalog/event-date-seating/idempotency",
          value: @idempotency_key
        )
      end

      def audit_key
        "catalog-event-date-seating-#{@event_date_id}-#{idempotency_digest}"
      end

      def invalid(key)
        business_error(key, :unprocessable_entity)
      end

      def business_error(key, status)
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.#{key}"),
          code: key.to_s,
          status:
        )
      end

      def not_found
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.event_date_not_found"),
          code: "event_date_not_found",
          status: :not_found
        )
      end

      def unauthorized
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.unauthorized"),
          code: "unauthorized",
          status: :forbidden
        )
      end

      def invalid_idempotency_key
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.invalid_idempotency_key"),
          code: "invalid_idempotency_key",
          status: :bad_request
        )
      end

      def idempotency_conflict
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.idempotency_conflict"),
          code: "idempotency_conflict",
          status: :conflict
        )
      end

      def seat_inventory_frozen
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.seat_inventory_frozen"),
          code: "seat_inventory_frozen",
          status: :conflict
        )
      end

      def invalid_record(record)
        Core::BusinessError.new(
          I18n.t("catalog.event_date_seating.errors.invalid"),
          code: "invalid_event_date_seating",
          status: :unprocessable_entity,
          errors: record.errors.to_hash
        )
      end

      def storage_error(error)
        return seat_inventory_frozen if error.message == I18n.t("events.event_date_seat_map.errors.frozen_immutable")

        business_error(:invalid, :unprocessable_entity)
      end

      def digest(namespace, **value)
        Core::KeyedDigest.digest(
          namespace:,
          value: ActiveSupport::JSON.encode(canonicalize(value))
        )
      end

      def canonicalize(value)
        case value
        when Hash
          value.stringify_keys.sort.to_h { |key, nested| [ key, canonicalize(nested) ] }
        when Array
          value.map { |nested| canonicalize(nested) }
        else
          value.respond_to?(:as_json) ? value.as_json : value
        end
      end
    end
  end
end
