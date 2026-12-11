# frozen_string_literal: true

module Catalog
  class SeatSectionProduct < Catalog::ApplicationRecord
    self.table_name = "catalog_seat_section_products"

    belongs_to :product_access, class_name: "Catalog::ProductAccess", inverse_of: :seat_section_products

    validates :section_key, presence: true, uniqueness: { scope: :product_access_id }
    before_validation :lock_event_date_inventory
    before_destroy :lock_and_preserve_active_configuration, prepend: true
    validate :ticket_product_access
    validate :configured_set_is_eligible
    validate :previous_active_access_keeps_mapping, if: :changing_product_access?

    def self.ransackable_attributes(_auth_object = nil)
      %w[id product_access_id section_key created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[product_access]
    end

    private

    def ticket_product_access
      return if product_access_id.blank?

      access = Catalog::ProductAccess.includes(:event_product).find_by(id: product_access_id)
      product_type, product_status = Catalog::EventProduct.where(id: access&.event_product_id).pick(:type, :status)
      return if access&.venue? && access.seating_mode == "assigned_seating" && product_type == "ticket" &&
        product_status != "retired"

      errors.add(:product_access, I18n.t("catalog.seat_section_product.errors.ticket_access_required"))
    end

    def configured_set_is_eligible
      return if product_access.blank? || product_access.event_date.blank? || section_key.blank?

      result = Catalog::SeatSectionEligibility.call(
        event_date: product_access.event_date,
        mappings: mappings_for_event_date + [ self ]
      )
      return if result.success?

      errors.add(:section_key, result.error.message)
    end

    def mappings_for_event_date
      scope = self.class.joins(:product_access)
        .where(catalog_product_accesses: { event_date_id: product_access.event_date_id })
      scope = scope.where.not(id: id) if persisted?
      scope.includes(product_access: :event_product).to_a
    end

    def lock_event_date_inventory
      return unless self.class.connection.transaction_open?

      access_ids = [ product_access_id ]
      if persisted? && will_save_change_to_product_access_id?
        access_ids << product_access_id_in_database
      end
      access_rows = Catalog::ProductAccess.where(id: access_ids.compact).pluck(:event_product_id, :event_date_id)
      Catalog::ProductSeatingLock.acquire!(product_ids: access_rows.map(&:first))
      date_ids = access_rows.map(&:last)
      date_ids << product_access&.event_date_id
      Events::EventDateSeatMap.lock_inventory!(date_ids.compact)
    end

    def changing_product_access?
      persisted? && will_save_change_to_product_access_id?
    end

    def previous_active_access_keeps_mapping
      old_access = Catalog::ProductAccess.find_by(id: product_access_id_in_database)
      return unless old_access&.seating_mode == "assigned_seating"
      return unless Catalog::EventProduct.where(id: old_access.event_product_id).pick(:status) == "active"
      return if self.class.where(product_access_id: old_access.id).where.not(id:).exists?

      errors.add(:product_access, I18n.t("catalog.seat_section_product.errors.active_mapping_required"))
    end

    def lock_and_preserve_active_configuration
      lock_event_date_inventory
      access = Catalog::ProductAccess.find_by(id: product_access_id)
      return unless access&.seating_mode == "assigned_seating"
      return unless Catalog::EventProduct.where(id: access.event_product_id).pick(:status) == "active"
      return if self.class.where(product_access_id:).where.not(id:).exists?

      errors.add(:base, I18n.t("catalog.seat_section_product.errors.active_mapping_required"))
      throw :abort
    end
  end
end
