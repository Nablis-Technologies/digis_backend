# frozen_string_literal: true

module Catalog
  module Products
    # Marks an event product retired (permanently hidden from sale). Retired
    # products cannot be reactivated.
    class Deactivate < Core::BaseService
      def initialize(product:, actor: nil)
        @product = product
        @actor = actor
      end

      def call
        ActiveRecord::Base.transaction do
          Catalog::ProductSeatingLock.acquire!(product_ids: [ @product.id ])
          @product.lock!
          lock_seat_inventory!
          return success(@product) if @product.status == "retired"
          return failure_i18n("catalog.event_product.errors.active_required_for_retirement") unless @product.status == "active"

          disable_assigned_seating!
          @product.status = "retired"
          @product.save!
          record_audit!
          publish_outbox!

          success(@product)
        end
      rescue Core::Error => e
        failure(e)
      rescue ActiveRecord::RecordInvalid => e
        failure(Core::Error.new(e.record.errors.full_messages.join(", ")))
      end

      private

      def lock_seat_inventory!
        date_ids = Catalog::ProductAccess.where(event_product_id: @product.id, type: "venue")
          .order(:event_date_id).pluck(:event_date_id)
        Events::EventDateSeatMap.lock_inventory!(date_ids) if date_ids.any?
      end

      def disable_assigned_seating!
        access_ids = Catalog::ProductAccess.where(
          event_product_id: @product.id, type: "venue", seating_mode: "assigned_seating"
        ).order(:event_date_id).pluck(:id)
        return if access_ids.empty?

        Catalog::ProductAccess.where(id: access_ids).update_all(seating_mode: "general_admission", updated_at: Time.current)
        Catalog::SeatSectionProduct.where(product_access_id: access_ids).delete_all
      end

      def record_audit!
        Core::Audit::Record.call(
          audit_key: "catalog-product-retired-#{@product.id}",
          action: "catalog.product.retired",
          auditable_type: "Catalog::EventProduct",
          auditable_id: @product.id,
          actor_type: @actor&.class&.name,
          actor_id: @actor&.id,
          audited_changes: { status: [ "active", "retired" ] },
          metadata: { event_id: @product.event_id }
        )
      end

      def publish_outbox!
        Core::Outbox::Publish.call(
          topic: "catalog",
          event_type: "catalog.product.retired",
          aggregate: @product,
          payload: { product_id: @product.id, event_id: @product.event_id },
          idempotency_key: "catalog-product-retired-#{@product.id}"
        )
      end
    end
  end
end
