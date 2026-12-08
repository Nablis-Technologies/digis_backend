# frozen_string_literal: true

module Catalog
  class EventDateSeatingsController < Catalog::ApplicationController
    include Core::CommandResponse

    before_action :set_event_date
    before_action :authorize_event_date
    before_action :ensure_idempotency_key_present, only: :update

    def update
      configuration = seating_params
      revision = find_revision(configuration[:revision_id])
      result = Catalog::EventDateSeatings::Configure.call(
        event_date: @event_date,
        revision:,
        product_modes: configuration.fetch(:product_modes, []),
        actor: current_user,
        idempotency_key:
      )
      return render_service_result(result) if result.failure?

      data = Catalog::EventDateSeatingSerializer.new(result.value).attributes
      render_success(data:)
    end

    private

    def set_event_date
      @event = Events::Event.find(params[:event_id])
      @event_date = @event.event_dates.includes(:event, :venue).find(params[:event_date_id])
    end

    def authorize_event_date
      authorize @event_date, :configure?, policy_class: Catalog::EventDateSeatingPolicy
    end

    def find_revision(id)
      return if id.blank?

      Events::VenueSeatMapRevision.published.find_by!(id:, venue_id: @event_date.venue_id)
    end

    def seating_params
      params.require(:seating).permit(
        :revision_id,
        product_modes: [ :product_access_id, :seating_mode, { section_keys: [] } ]
      ).to_h.deep_symbolize_keys
    end
  end
end
