# frozen_string_literal: true

module Orders
  class ReconcilePaymentEventRecoveryJob < ApplicationJob
    queue_as :payments
    retry_on StandardError, wait: :polynomially_longer, attempts: 10

    def perform
      result = Orders::ReconcilePaymentEventRecovery.call
      raise result.error if result.failure?
    end
  end
end
