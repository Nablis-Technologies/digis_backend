# frozen_string_literal: true

module Catalog
  # Describes what a credential-bearing product grants — venue entry, stream
  # access, or parking. Each row is keyed by (product, event_date, type).
  # Rows become immutable once the first inventory reservation exists for the
  # product. Stream rows require `required_access_protection`; venue and
  # parking rows must leave it null. `type` is a business discriminator, not
  # STI, so inheritance is explicitly disabled.
  class ProductAccess < Catalog::ApplicationRecord
    self.table_name = "catalog_product_accesses"
    self.inheritance_column = nil

    ACCESS_TYPES = %w[venue stream parking].freeze
    PROTECTION_LEVELS = %w[public soft_gated signed].freeze
    SEATING_MODES = %w[general_admission assigned_seating].freeze

    belongs_to :event_product, class_name: "Catalog::EventProduct",
               inverse_of: :product_accesses
    belongs_to :event_date, class_name: "Events::EventDate",
               inverse_of: :product_accesses
    has_many :product_access_zones,
             class_name: "Catalog::ProductAccessZone",
             inverse_of: :product_access,
             dependent: :destroy
    has_many :seat_section_products, class_name: "Catalog::SeatSectionProduct",
             inverse_of: :product_access, dependent: :destroy
    has_many :event_seat_reservations, class_name: "Catalog::EventSeatReservation",
             inverse_of: :product_access, dependent: :restrict_with_exception

    after_initialize :default_seating_mode, if: :new_record?
    before_validation :lock_seat_inventory, if: :venue_access_invariant_changes?
    before_validation :default_seating_mode
    after_update :remove_section_mappings_when_disabled, if: :seating_mode_disabled?

    validates :event_product, presence: true
    validates :event_date, presence: true
    validates :type, presence: true, inclusion: { in: ACCESS_TYPES }
    validates :event_date_id, uniqueness: { scope: %i[event_product_id type] }
    validates :usage_limit,
              numericality: { only_integer: true, greater_than: 0 },
              allow_nil: true
    validates :required_access_protection,
              inclusion: { in: PROTECTION_LEVELS },
              allow_nil: true
    validate :event_date_belongs_to_product_event
    validate :stream_protection_required
    validate :non_stream_protection_must_be_blank
    validate :valid_seating_mode
    validate :assigned_mode_cannot_be_disabled_after_freeze, if: :assigned_mode_to_ga?
    validate :mapped_access_event_date_is_immutable, if: :will_save_change_to_event_date_id?
    validate :mapped_access_product_type_is_immutable, if: :mapped_access_product_or_type_changed?

    scope :for_product, ->(product) { where(event_product: product) }
    scope :by_type, ->(type) { where(type: type) }

    def venue?
      type == "venue"
    end

    def stream?
      type == "stream"
    end

    def parking?
      type == "parking"
    end

    def self.ransackable_attributes(_auth_object = nil)
      %w[id event_product_id event_date_id type seating_mode required_access_protection
         usage_limit opens_offset_seconds closes_offset_seconds
         created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event_product event_date product_access_zones seat_section_products]
    end

    private

    def default_seating_mode
      self.seating_mode = "general_admission" if venue? && seating_mode.nil?
    end

    def valid_seating_mode
      if venue?
        errors.add(:seating_mode, :invalid) unless SEATING_MODES.include?(seating_mode)
        validate_assigned_seating if seating_mode == "assigned_seating"
      elsif !seating_mode.nil?
        errors.add(:seating_mode, :invalid)
      end
    end

    def validate_assigned_seating
      product_type, product_status = Catalog::EventProduct.where(id: event_product_id).pick(:type, :status)
      if product_type != "ticket" || product_status == "retired"
        errors.add(:seating_mode, I18n.t("catalog.product_access.errors.ticket_product_required"))
      end
      if product_status == "active" && seating_mode_in_database != "assigned_seating"
        errors.add(:seating_mode, I18n.t("catalog.product_access.errors.assigned_mode_draft_only"))
      end
      return if Events::EventDateSeatMap.active.exists?(event_date_id: event_date_id)

      errors.add(:seating_mode, I18n.t("catalog.product_access.errors.active_map_required"))
    end

    def assigned_mode_to_ga?
      seating_mode == "general_admission" && seating_mode_in_database == "assigned_seating"
    end

    def assigned_mode_cannot_be_disabled_after_freeze
      return unless Events::EventDateSeatMap.active.where(event_date_id:).where.not(seat_inventory_frozen_at: nil).exists?

      errors.add(:seating_mode, I18n.t("catalog.product_access.errors.assigned_mode_frozen"))
    end

    def venue_access_invariant_changes?
      seating_mode_in_database? && venue_in_database? &&
        (new_record? || will_save_change_to_type? || will_save_change_to_event_date_id? ||
          will_save_change_to_event_product_id? || will_save_change_to_seating_mode?)
    end

    def seating_mode_in_database?
      seating_mode == "assigned_seating" || attribute_in_database("seating_mode") == "assigned_seating"
    end

    def venue_in_database?
      venue? || attribute_in_database("type") == "venue"
    end

    def lock_seat_inventory
      return unless self.class.connection.transaction_open?

      product_ids = [ event_product_id ]
      product_ids << event_product_id_in_database if persisted? && will_save_change_to_event_product_id?
      Catalog::ProductSeatingLock.acquire!(product_ids:)
      date_ids = [ event_date_id ]
      date_ids << event_date_id_in_database if persisted? && will_save_change_to_event_date_id?
      Events::EventDateSeatMap.lock_inventory!(date_ids.compact)
    end

    def mapped_access_event_date_is_immutable
      return if seating_mode != "assigned_seating"
      return if new_record? || id.blank?
      return unless seat_section_products.exists?

      errors.add(:event_date, I18n.t("catalog.product_access.errors.mapped_date_immutable"))
    end

    def mapped_access_product_or_type_changed?
      will_save_change_to_event_product_id? || will_save_change_to_type?
    end

    def mapped_access_product_type_is_immutable
      return if seating_mode != "assigned_seating" || new_record? || id.blank?
      return unless seat_section_products.exists?

      errors.add(:base, I18n.t("catalog.product_access.errors.mapped_identity_immutable"))
    end

    def seating_mode_disabled?
      saved_change_to_seating_mode? && seating_mode != "assigned_seating"
    end

    def remove_section_mappings_when_disabled
      Catalog::SeatSectionProduct.where(product_access_id: id).order(:id).to_a.each(&:destroy!)
    end

    def event_date_belongs_to_product_event
      return if event_product.blank? || event_date.blank?
      return if event_product.event_id == event_date.event_id

       errors.add(:event_date, I18n.t("catalog.product_access.errors.event_date_event_mismatch"))
    end

    def stream_protection_required
      return unless type == "stream" && required_access_protection.blank?

       errors.add(:required_access_protection, I18n.t("catalog.product_access.errors.stream_protection_required"))
    end

    def non_stream_protection_must_be_blank
      return unless type != "stream" && required_access_protection.present?

       errors.add(:required_access_protection, I18n.t("catalog.product_access.errors.non_stream_protection_blank"))
    end
  end
end
