# frozen_string_literal: true

module Catalog
  # Anything an attendee can select, claim, or purchase. Ticket products
  # require exactly one `Ticketing::TicketType` row; all other product types
  # must not have one. Status transitions: draft → active → retired (one-way). Retired products are permanently hidden from sale and cannot be reactivated.
  # Inventory mode determines how capacity is tracked: unlimited (no caps),
  # event_wide (single pool), per_date (daily pools), or both.
  class EventProduct < Catalog::ApplicationRecord
    self.table_name = "catalog_event_products"
    self.inheritance_column = nil

    PRODUCT_TYPES = %w[
      ticket parking merchandise food donation digital_addon other
    ].freeze
    CREDENTIAL_PRODUCT_TYPES = %w[ticket parking].freeze
    ADMISSION_ADD_ON_TYPES = %w[parking merchandise food donation digital_addon].freeze
    REFUND_POLICIES = %w[full_or_partial full_only].freeze
    INVENTORY_MODES = %w[unlimited event_wide per_date event_wide_and_per_date].freeze
    STATUSES = %w[draft active retired].freeze

    belongs_to :event, class_name: "Events::Event", inverse_of: :event_products
    has_one :ticket_type,
            class_name: "Ticketing::TicketType",
            inverse_of: :event_product,
            dependent: :destroy
    has_many :prices,
             class_name: "Catalog::ProductPrice",
             inverse_of: :event_product,
             dependent: :destroy
    has_many :inventories,
             class_name: "Catalog::ProductInventory",
             inverse_of: :event_product,
             dependent: :destroy
    has_many :venue_capacity_reservations,
             class_name: "Catalog::VenueCapacityReservation",
             inverse_of: :event_product
    has_many :product_accesses,
             class_name: "Catalog::ProductAccess",
             inverse_of: :event_product,
             dependent: :destroy
    has_many :product_date_allocations,
             class_name: "Catalog::ProductDateAllocation",
             inverse_of: :event_product,
             dependent: :destroy

    validates :event, presence: true
    validates :name, presence: true
    validates :type, presence: true, inclusion: { in: PRODUCT_TYPES }
    validates :status, presence: true, inclusion: { in: STATUSES }
    validates :inventory_mode, presence: true, inclusion: { in: INVENTORY_MODES }
    validates :schedule_change_refund_policy,
              presence: true,
              inclusion: { in: REFUND_POLICIES }
    validates :min_per_order,
              numericality: { only_integer: true, greater_than_or_equal_to: 1 }
    validates :max_per_order,
              numericality: { only_integer: true, greater_than_or_equal_to: 1 },
              allow_nil: true
    validate :max_per_order_gte_min
    validate :sales_window_order
    validate :ticket_type_presence_policy
    validate :sales_window_immutable_while_seat_mapped, if: :sales_window_changed?
    before_validation :lock_seat_inventory_for_sales_window_change, if: :sales_window_changed?

    scope :active, -> { where(status: "active") }
    scope :tickets, -> { where(type: "ticket") }

    def ticket?
      type == "ticket"
    end

    def parking?
      type == "parking"
    end

    def credential_bearing?
      CREDENTIAL_PRODUCT_TYPES.include?(type)
    end

    def self.ransackable_attributes(_auth_object = nil)
      %w[
        id event_id name type status inventory_mode allow_custom_price
        sales_start_at sales_end_at min_per_order max_per_order
        schedule_change_refund_policy sort_order created_at updated_at
      ]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event ticket_type product_accesses product_date_allocations]
    end

    private

    def max_per_order_gte_min
      return if max_per_order.blank? || min_per_order.blank?
      return if max_per_order >= min_per_order

      errors.add(:max_per_order, I18n.t("catalog.event_product.errors.max_per_order_gte_min"))
    end

    def sales_window_order
      return if sales_start_at.blank? || sales_end_at.blank?
      return if sales_end_at > sales_start_at

      errors.add(:sales_end_at, I18n.t("catalog.event_product.errors.sales_end_after_start"))
    end

    def ticket_type_presence_policy
      if ticket?
        errors.add(:ticket_type, I18n.t("catalog.event_product.errors.ticket_type_required")) if ticket_type.blank?
      else
        errors.add(:ticket_type, I18n.t("catalog.event_product.errors.ticket_type_not_allowed")) if ticket_type.present?
      end
    end

    def sales_window_changed?
      will_save_change_to_sales_start_at? || will_save_change_to_sales_end_at?
    end

    def lock_seat_inventory_for_sales_window_change
      return if id.blank? || !self.class.connection.transaction_open?

      Catalog::ProductSeatingLock.acquire!(product_ids: [ id ])
      date_ids = product_accesses.where(type: "venue").order(:event_date_id).pluck(:event_date_id)
      Events::EventDateSeatMap.lock_inventory!(date_ids) if date_ids.any?
    end

    def sales_window_immutable_while_seat_mapped
      return if id.blank?
      return unless Catalog::SeatSectionProduct.joins(:product_access).exists?(
        catalog_product_accesses: { event_product_id: id, seating_mode: "assigned_seating" }
      )

      errors.add(:sales_start_at, I18n.t("catalog.event_product.errors.sales_window_immutable_with_seats"))
    end
  end
end
