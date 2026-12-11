# frozen_string_literal: true

module Orders
  # Immutable evidence of an in-person cash payment accepted by an authorized
  # cashier. It is deliberately separate from provider-backed Payments.
  class ManualTender < Orders::ApplicationRecord
    self.table_name = "orders_manual_tenders"

    belongs_to :order, class_name: "Orders::Order", inverse_of: :manual_tender
    belongs_to :accepted_by, class_name: "Core::User"
    has_many :refunds, class_name: "Orders::Refund", inverse_of: :manual_tender,
             dependent: :restrict_with_exception
    has_many :finance_ledger_entries, class_name: "Finance::LedgerEntry", inverse_of: :manual_tender,
             dependent: :restrict_with_exception
    has_many :cancellation_snapshots, class_name: "Events::EventCancellationManualTender",
             inverse_of: :manual_tender, dependent: :restrict_with_exception

    before_validation :normalize_values
    before_update :prevent_mutation
    before_destroy :prevent_mutation

    validates :status, inclusion: { in: [ "accepted" ] }
    validates :tendered_minor, :amount_due_minor, :received_minor,
              numericality: { only_integer: true, greater_than: 0 }
    validates :change_minor, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validates :currency, format: { with: /\A[A-Z]{3}\z/ }
    validates :receipt_reference, length: { maximum: 120 }, allow_nil: true
    validates :idempotency_key_digest, :request_digest,
              format: { with: /\A[0-9a-f]{64}\z/ }
    validates :accepted_at, :accepted_by, presence: true
    validates :order_id, uniqueness: true
    validate :amounts_reconcile
    validate :order_amount_and_currency_match

    def self.ransackable_attributes(_auth_object = nil)
      %w[id order_id accepted_by_id status tendered_minor amount_due_minor received_minor change_minor currency
         receipt_reference accepted_at created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[order accepted_by refunds finance_ledger_entries cancellation_snapshots]
    end

    private

    def normalize_values
      self.status = status.to_s.strip.downcase.presence
      self.currency = currency.to_s.strip.upcase.presence
      self.receipt_reference = receipt_reference.to_s.strip.presence
    end

    def amounts_reconcile
      return if tendered_minor.blank? || amount_due_minor.blank? || received_minor.blank? || change_minor.blank?
      return if tendered_minor >= amount_due_minor && received_minor == amount_due_minor &&
        change_minor == tendered_minor - received_minor

      errors.add(:tendered_minor, :invalid)
    end

    def order_amount_and_currency_match
      return if order.blank?
      return if amount_due_minor == order.total_minor && currency == order.charge_currency

      errors.add(:order, :invalid)
    end

    def prevent_mutation
      raise ActiveRecord::ReadOnlyRecord, I18n.t("errors.messages.immutable")
    end
  end
end
