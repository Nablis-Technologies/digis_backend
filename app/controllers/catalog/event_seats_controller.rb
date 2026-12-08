# frozen_string_literal: true

module Catalog
  class EventSeatsController < Catalog::ApplicationController
    include Core::CommandResponse

    before_action :set_seat
    before_action :ensure_idempotency_key_present, only: :update

    def update
      authorize @seat, :update?, policy_class: Catalog::EventSeatPolicy
      result = Catalog::EventSeatOperations::SetStatus.call(
        seat: @seat,
        status: seat_params[:status],
        actor: current_user,
        reason: seat_params[:reason],
        idempotency_key:
      )
      return render_service_result(result) if result.failure?

      render_success(data: { id: result.value.id, status: result.value.status })
    end

    private

    def set_seat
      event = Events::Event.find_by(id: params[:event_id])
      raise ActiveRecord::RecordNotFound unless event
      raise ActiveRecord::RecordNotFound unless event.event_dates.where(id: params[:event_date_id]).exists?

      @seat = Events::EventSeat.joins(event_date_seat_map: :event_date)
        .includes(event_date_seat_map: { event_date: :event })
        .where(events_event_dates: { event_id: event.id, id: params[:event_date_id] })
        .where(events_event_date_seat_maps: { status: "active" })
        .find_by(id: params[:seat_id])
      raise ActiveRecord::RecordNotFound unless @seat
    end

    def seat_params
      params.require(:seat).permit(:status, :reason)
    end
  end
end
