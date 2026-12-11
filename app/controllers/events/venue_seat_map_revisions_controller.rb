# frozen_string_literal: true

module Events
  class VenueSeatMapRevisionsController < Events::ApplicationController
    include Core::CommandResponse
    include Core::Pagination

    before_action :set_event_date
    before_action :authorize_event_date
    before_action :ensure_idempotency_key_present, only: %i[create update publish]
    before_action :set_revision, only: %i[show update publish]

    def index
      revisions = revision_scope.order(version: :desc, id: :desc)
      total_count = revisions.count
      revisions = paginated_request? ? apply_pagination(revisions) : revisions.limit(default_per_page)

      render_success(
        data: revisions,
        pagination: pagination_metadata(total_count),
        serializer_options: { serializer: Events::VenueSeatMapRevisionSummarySerializer }
      )
    end

    def show
      render_success(data: @revision, serializer_options: { serializer: Events::VenueSeatMapRevisionSerializer })
    end

    def create
      result = Events::SeatMaps::CreateDraft.call(
        event_date: @event_date,
        actor: current_user,
        geometry: params.require(:geometry),
        idempotency_key:
      )
      render_service_result(
        result,
        success_status: :created,
        serializer_options: { serializer: Events::VenueSeatMapRevisionSerializer }
      )
    end

    def update
      result = Events::SeatMaps::UpdateDraft.call(
        revision: @revision,
        actor: current_user,
        geometry: params.require(:geometry),
        idempotency_key:
      )
      render_service_result(
        result,
        serializer_options: { serializer: Events::VenueSeatMapRevisionSerializer }
      )
    end

    def publish
      result = Events::SeatMaps::Publish.call(
        revision: @revision,
        actor: current_user,
        idempotency_key:
      )
      render_service_result(
        result,
        serializer_options: { serializer: Events::VenueSeatMapRevisionSerializer }
      )
    end

    private

    def set_event_date
      @event = Events::Event.find(params[:event_id])
      @event_date = @event.event_dates.includes(:event, :venue).find(params[:event_date_id])
    end

    def authorize_event_date
      authorize @event_date, :manage?, policy_class: Events::VenueSeatMapRevisionPolicy
    end

    def set_revision
      @revision = revision_scope.find(params[:id])
    end

    def revision_scope
      scope = Events::VenueSeatMapRevision.where(venue_id: @event_date.venue_id)
      return scope if platform_admin?

      scope.where(status: "published").or(scope.where(source_event_id: @event.id))
    end

    def platform_admin?
      current_user&.has_role?("SUPER_ADMIN") || current_user&.has_role?("ADMIN") ||
        current_user&.has_role?("CORE_ADMIN")
    end
  end
end
