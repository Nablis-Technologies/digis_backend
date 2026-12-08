# frozen_string_literal: true

module Admin
  module Orders
    class RefundResolutionPolicy < Core::ApplicationPolicy
      FIELDS = %i[id payment_id manual_tender_id billing_purchase_id type amount_minor currency status reason_code created_at updated_at].freeze
      BILLING_PERMISSION = "orders.billing_refund.resolve_manual"
      CASH_PERMISSION = "orders.manual_order_refund.resolve"

      def resolve_manual?
        return false unless user
        return user.super_admin? || user.has_permission?(CASH_PERMISSION) == true if record.manual_tender_id.present?

        user.super_admin? || user.has_permission?(BILLING_PERMISSION) == true
      end

      VISIBILITY = {
        resolve_manual: {
          admin: { fields: FIELDS, include: [] },
          default: { fields: [], include: [] }
        }
      }.freeze
    end
  end
end
