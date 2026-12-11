# frozen_string_literal: true

module Finance
  # Posts a successful item refund as a negative organizer fact. Unaccepted
  # payment reversals are deliberately ignored because they never posted sale
  # proceeds and therefore must not manufacture an organizer loss.
  class PostRefund < Core::BaseService
    include Finance::LedgerPostingSupport

    def initialize(refund:, at: Time.current)
      @refund_id = refund.id
      @at = at.to_time.utc
    end

    def call
      entry = ActiveRecord::Base.transaction do
        source_ids = Orders::Refund.where(id: @refund_id).pick(:payment_id, :manual_tender_id)
        raise ActiveRecord::RecordNotFound unless source_ids

        if source_ids.last
          source = Orders::ManualTender.lock.find(source_ids.last)
          refund = Orders::Refund.lock.find(@refund_id)
        else
          refund = Orders::Refund.lock.find(@refund_id)
          source = Orders::Payment.lock.find(refund.payment_id)
        end
        next if source.is_a?(Orders::Payment) && source.billing_payment?

        order = Orders::Order.lock.find(source.order_id)
        event = Events::Event.lock.find(order.event_id)
        next unless refund.status == "succeeded" && refund.type == "item_refund" && source_accepted?(source)

        create_entry!(
          organization_id: event.organization_id,
          event_id: event.id,
          order_id: order.id,
          payment_id: source.is_a?(Orders::Payment) ? source.id : nil,
          manual_tender_id: source.is_a?(Orders::ManualTender) ? source.id : nil,
          refund_id: refund.id,
          type: "refund",
          amount_minor: -convert_to_settlement(refund.amount_minor, order),
          currency: order.settlement_currency,
          available_at: at,
          idempotency_key: "finance-refund-#{refund.id}",
          description: entry_description(:refund),
          created_at: at
        )
      end
      success(entry)
    rescue ActiveRecord::RecordInvalid
      failure(finance_error(:ledger_entry_invalid, code: "ledger_entry_invalid", status: :conflict))
    rescue ActiveRecord::RecordNotFound
      failure(finance_error(:source_not_found, code: "source_not_found", status: :not_found))
    end

    private

    attr_reader :at

    def source_accepted?(source)
      if source.is_a?(Orders::Payment)
        source.accepted_at.present? && source.status == "succeeded"
      else
        source.status == "accepted" && source.accepted_at.present?
      end
    end
  end
end
