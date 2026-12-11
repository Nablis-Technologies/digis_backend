# frozen_string_literal: true

module Ticketing
  # Immutable seat identity attached to a durable admission slot. Refunds and
  # gift expiry close an assignment without erasing its historical seat link.
  class AdmissionSlotSeatAssignment < Ticketing::ApplicationRecord
    self.table_name = "ticketing_admission_slot_seat_assignments"

    STATUSES = %w[assigned released].freeze
    RELEASE_REASONS = %w[item_refunded gift_expired].freeze
    IDENTITY_ATTRIBUTES = %w[
      admission_slot_id event_date_id event_seat_id event_seat_reservation_id assigned_at
    ].freeze

    belongs_to :admission_slot, class_name: "Ticketing::AdmissionSlot", inverse_of: :seat_assignments
    belongs_to :event_date, class_name: "Events::EventDate"
    belongs_to :event_seat, class_name: "Events::EventSeat", inverse_of: :seat_assignments
    belongs_to :event_seat_reservation, class_name: "Catalog::EventSeatReservation", inverse_of: :seat_assignment
    belongs_to :release_refund_item, class_name: "Orders::RefundItem", optional: true

    validates :status, presence: true, inclusion: { in: STATUSES }
    validates :assigned_at, presence: true
    validates :release_reason, inclusion: { in: RELEASE_REASONS }, allow_nil: true
    validate :assignment_state_matches
    validate :reservation_matches_slot
    validate :refund_item_matches_assignment
    validate :identity_is_immutable
    validate :history_transition

    scope :active, -> { where(status: "assigned") }

    def assigned? = status == "assigned"
    def released? = status == "released"

    def self.ransackable_attributes(_auth_object = nil)
      %w[id admission_slot_id event_date_id event_seat_id event_seat_reservation_id
         release_refund_item_id status release_reason assigned_at released_at created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[admission_slot event_date event_seat event_seat_reservation release_refund_item]
    end

    private

    def assignment_state_matches
      if assigned?
        errors.add(:released_at, :invalid) if released_at.present?
        errors.add(:release_reason, :invalid) if release_reason.present?
        errors.add(:release_refund_item, :invalid) if release_refund_item_id.present?
      elsif released?
        errors.add(:released_at, :blank) if released_at.blank?
        errors.add(:release_reason, :blank) if release_reason.blank?
        errors.add(:release_refund_item, :invalid) if release_reason == "item_refunded" && release_refund_item_id.blank?
        errors.add(:release_refund_item, :invalid) if release_reason == "gift_expired" && release_refund_item_id.present?
      end
    end

    def reservation_matches_slot
      return if admission_slot.blank? || event_date.blank? || event_seat.blank? || event_seat_reservation.blank?

      ticket = admission_slot.ticket
      reservation = event_seat_reservation
      seat_date_id = if event_seat.association(:event_date_seat_map).loaded?
        event_seat.event_date_seat_map.event_date_id
      else
        Events::EventDateSeatMap.where(id: event_seat.event_date_seat_map_id).pick(:event_date_id)
      end
      valid = ticket.order_item_id.present? &&
        seat_date_id.to_s == event_date_id.to_s &&
        reservation.event_date_id.to_s == event_date_id.to_s &&
        reservation.event_seat_id.to_s == event_seat_id.to_s &&
        reservation.order_item_id.to_s == ticket.order_item_id.to_s &&
        reservation.package_unit_number == ticket.unit_number &&
        reservation.admission_position == admission_slot.position &&
        reservation.status == (assigned? ? "committed" : "released")
      errors.add(:event_seat_reservation, :invalid) unless valid
    end

    def refund_item_matches_assignment
      return unless release_refund_item

      ticket = admission_slot&.ticket
      valid = release_refund_item.ticket_id.to_s == ticket&.id.to_s &&
        release_refund_item.order_item_id.to_s == ticket&.order_item_id.to_s &&
        (release_refund_item.event_date_id.blank? || release_refund_item.event_date_id.to_s == event_date_id.to_s)
      errors.add(:release_refund_item, :invalid) unless valid
    end

    def identity_is_immutable
      return unless persisted?

      changed = changes_to_save.keys & IDENTITY_ATTRIBUTES
      errors.add(:base, :immutable) if changed.any?
    end

    def history_transition
      return unless persisted?
      return if status_in_database == status && changes_to_save.except("updated_at").empty?

      valid_transition = status_in_database == "assigned" && released?
      errors.add(:status, :invalid) unless valid_transition
    end
  end
end
