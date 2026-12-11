# frozen_string_literal: true

module Catalog
  class ProductSeatingLock
    def self.acquire!(product_ids:)
      keys = Array(product_ids).compact.uniq.sort.map { |id| [ "catalog-product-seating", id ] }
      Core::Database::AdvisoryLock.acquire_all!(*keys) if keys.any?
    end
  end
end
