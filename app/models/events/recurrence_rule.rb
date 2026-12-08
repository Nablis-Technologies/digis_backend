# frozen_string_literal: true

module Events
  class RecurrenceRule < Events::ApplicationRecord
    self.table_name = "events_recurrence_rules"
    self.inheritance_column = nil

    belongs_to :event, class_name: "Events::Event", inverse_of: :recurrence_rule

    before_destroy :destroy_generated_dates

    validates :rrule, :timezone, :dtstart_local, presence: true
    validates :duration_seconds,
              numericality: { greater_than: 0, only_integer: true }

    def self.ransackable_attributes(_auth_object = nil)
      %w[id event_id rrule timezone dtstart_local duration_seconds
         generated_until active exdates rdates created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[event]
    end

    private

    # Removing a recurrence rule must also remove the dates it generated,
    # otherwise they orphan (and a recreated rule would duplicate them).
    def destroy_generated_dates
      date_scope = event.event_dates.where("source_key LIKE ?", "recurrence-#{id}-%")
      date_ids = date_scope.select(:id)
      if Catalog::EventSeatReservation.where(event_date_id: date_ids).exists? ||
          Ticketing::AdmissionSlotSeatAssignment.where(event_date_id: date_ids).exists?
        errors.add(:base, I18n.t("events.recurrence_rule.errors.seat_history_prevents_date_deletion"))
        throw :abort
      end

      dates = date_scope.preload(
        :event_participants, :access_zones, :event_stream, :refund_items, :event_date_seat_maps,
        :event_seat_reservations, :admission_slot_seat_assignments
      ).to_a
      dates.each(&:destroy!)
    end
  end
end
