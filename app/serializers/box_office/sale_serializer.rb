# frozen_string_literal: true

module BoxOffice
  class SaleSerializer < ActiveModel::Serializer
    attribute :order do
      sale_order(object.order)
    end

    attribute :payment do
      sale_payment(object.payment)
    end

    attribute :manual_tender do
      sale_manual_tender(object.manual_tender)
    end

    attribute :replayed

    private

    def sale_order(order)
      {
        id: order.id,
        event_id: order.event_id,
        status: order.status,
        sales_channel: order.sales_channel,
        subtotal_minor: order.subtotal_minor,
        total_minor: order.total_minor,
        currency: order.charge_currency,
        created_at: order.created_at
      }
    end

    def sale_payment(payment)
      return unless payment

      {
        id: payment.id,
        provider: payment.provider,
        payment_method: payment.payment_method,
        status: payment.status,
        amount_minor: payment.amount_minor,
        currency: payment.currency,
        checkout_url: payment.checkout_url
      }
    end

    def sale_manual_tender(tender)
      return unless tender

      {
        id: tender.id,
        status: tender.status,
        tendered_minor: tender.tendered_minor,
        amount_due_minor: tender.amount_due_minor,
        received_minor: tender.received_minor,
        change_minor: tender.change_minor,
        currency: tender.currency,
        receipt_reference: tender.receipt_reference,
        accepted_at: tender.accepted_at
      }
    end
  end
end
