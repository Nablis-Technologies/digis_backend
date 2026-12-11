# frozen_string_literal: true

module BoxOffice
  class SalePolicy < Core::ApplicationPolicy
    def create?
      Events::AuthorizationResolver.can_accept_box_office_sale?(user, record)
    end
  end
end
