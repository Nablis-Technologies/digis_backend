# frozen_string_literal: true

module Catalog
  module Public
    class SeatMapsController < Events::ApplicationController
      include Core::CommandResponse

      skip_before_action :authenticate_user
      skip_authorization only: %i[show seats]
      before_action :set_public_scope

      def show
        result = SeatMapQuery.call(
          event_date: @event_date,
          event_product: @event_product,
          section_key: nil,
          cursor: nil,
          limit: nil,
          at: @at
        )
        render_public_result(result)
      end

      def seats
        result = SeatMapQuery.call(
          event_date: @event_date,
          event_product: @event_product,
          section_key: params[:section_key],
          cursor: params[:cursor],
          limit: params[:limit],
          at: @at
        )
        render_public_result(result)
      end

      private

      def set_public_scope
        @at = Time.current
        @event = Events::Event.publicly_visible.find_by(slug: params[:event_slug])
        return render_not_found unless @event

        @event_date = Events::EventDate.where(event_id: @event.id).find_by(id: params[:event_date_id])
        return render_not_found unless @event_date

        @event_product = Catalog::EventProduct.active.tickets
          .where(event_id: @event.id).find_by(id: params[:event_product_id])
        render_not_found unless @event_product
      end

      def render_public_result(result)
        return render_service_result(result) if result.failure?

        response = result.value
        expires_in 5.seconds, public: true
        return unless stale?(etag: response.etag, public: true)

        data = Catalog::Public::SeatMapSerializer.new(response).attributes
        render_success(data:)
      end

      def render_not_found
        render_error(I18n.t("errors.not_found", model: "seat map"), status: :not_found)
      end
    end
  end
end
