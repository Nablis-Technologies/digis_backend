# frozen_string_literal: true

class CreateCatalogSeatSectionProducts < ActiveRecord::Migration[8.1]
  def change
    create_table :catalog_seat_section_products, id: :uuid, default: -> { "uuidv7()" } do |t|
      t.uuid :product_access_id, null: false
      t.string :section_key, null: false
      t.timestamps
    end

    add_foreign_key :catalog_seat_section_products, :catalog_product_accesses, column: :product_access_id,
                    name: "fk_catalog_seat_section_products_access"
    add_index :catalog_seat_section_products, %i[product_access_id section_key], unique: true,
              name: "idx_seat_section_products_access_section"
    add_check_constraint :catalog_seat_section_products, "length(btrim(section_key)) > 0",
                         name: "catalog_seat_section_products_section_key_check"
  end
end
