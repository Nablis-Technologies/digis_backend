# frozen_string_literal: true

module Events
  class VenueSeatMapRevision < Events::ApplicationRecord
    self.table_name = "events_venue_seat_map_revisions"

    STATUSES = %w[draft published].freeze
    ROOT_KEYS = %w[shapes sections seats].freeze
    SHAPE_SCHEMAS = {
      "circle" => %w[type x y radius],
      "line" => %w[type x y x2 y2],
      "polygon" => %w[type points],
      "rectangle" => %w[type x y width height]
    }.freeze
    SECTION_KEYS = %w[key label].freeze
    SEAT_KEYS = %w[key section_key row label x y].freeze
    SEAT_FEATURE_KEYS = %w[features].freeze
    MAX_COORDINATE = 10_000
    MAX_SHAPES = 1_000
    MAX_SECTIONS = 1_000
    MAX_SEATS = 10_000

    belongs_to :venue, class_name: "Events::Venue",
               inverse_of: :venue_seat_map_revisions
    belongs_to :source_event, class_name: "Events::Event", optional: true
    belongs_to :created_by, class_name: "Core::User", optional: true
    has_many :event_date_seat_maps, class_name: "Events::EventDateSeatMap",
             inverse_of: :venue_seat_map_revision,
             dependent: :restrict_with_exception

    validates :version, numericality: { only_integer: true, greater_than: 0 }
    validates :status, inclusion: { in: STATUSES }
    validates :geometry, presence: true
    validate :geometry_is_supported
    validate :published_revision_is_immutable
    validate :published_revision_has_timestamp

    scope :published, -> { where(status: "published") }

    def self.ransackable_attributes(_auth_object = nil)
      %w[id venue_id version status published_at created_at updated_at]
    end

    def self.ransackable_associations(_auth_object = nil)
      %w[venue event_date_seat_maps]
    end

    def published?
      status == "published"
    end

    private

    def geometry_is_supported
      return if geometry.nil?
      return errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.geometry_object")) unless geometry.is_a?(Hash)
      return errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.geometry_keys")) unless
        geometry.keys.all? { |key| ROOT_KEYS.include?(key) } && ROOT_KEYS.all? { |key| geometry.key?(key) }

      shapes, sections, seats = geometry.values_at(*ROOT_KEYS)
      return errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.geometry_arrays")) unless
        [ shapes, sections, seats ].all?(Array)
      return errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.map_size")) if
        shapes.size > MAX_SHAPES || sections.size > MAX_SECTIONS || seats.size > MAX_SEATS

      validate_shapes(shapes)
      validate_seats(seats, validate_sections(sections))
    end

    def validate_shapes(shapes)
      shapes.each do |shape|
        errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.invalid_shape")) unless valid_shape?(shape)
      end
    end

    def valid_shape?(shape)
      return false unless shape.is_a?(Hash)

      schema = SHAPE_SCHEMAS[shape["type"]]
      return false unless schema && shape.keys.sort == schema.sort

      case shape["type"]
      when "circle" then valid_circle?(shape)
      when "line" then coordinates_valid?(shape.values_at("x", "y", "x2", "y2"))
      when "polygon" then valid_polygon?(shape["points"])
      when "rectangle" then valid_rectangle?(shape)
      end
    end

    def valid_circle?(shape)
      x, y, radius = shape.values_at("x", "y", "radius")
      coordinates_valid?([ x, y, radius ]) && radius.positive? &&
        x - radius >= 0 && y - radius >= 0 &&
        x + radius <= MAX_COORDINATE && y + radius <= MAX_COORDINATE
    end

    def valid_rectangle?(shape)
      x, y, width, height = shape.values_at("x", "y", "width", "height")
      coordinates_valid?([ x, y, width, height ]) && width.positive? && height.positive? &&
        x + width <= MAX_COORDINATE && y + height <= MAX_COORDINATE
    end

    def valid_polygon?(points)
      points.is_a?(Array) && points.length >= 3 &&
        points.all? { |point| point.is_a?(Array) && point.length == 2 && coordinates_valid?(point) }
    end

    def coordinates_valid?(values)
      values.all? { |value| coordinate?(value) }
    end

    def validate_sections(sections)
      keys = sections.filter_map { |section| section["key"] if section.is_a?(Hash) && valid_section?(section) }
      errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.duplicate_section_keys")) unless
        keys.uniq.length == keys.length
      sections.each do |section|
        errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.invalid_section")) unless valid_section?(section)
      end
      keys
    end

    def valid_section?(section)
      section.is_a?(Hash) && section.keys.sort == SECTION_KEYS.sort &&
        valid_key?(section["key"]) && valid_text?(section["label"], maximum: 100)
    end

    def validate_seats(seats, section_keys)
      keys = seats.filter_map { |seat| seat["key"] if seat.is_a?(Hash) && valid_seat?(seat, section_keys) }
      errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.duplicate_seat_keys")) unless
        keys.uniq.length == keys.length
      seats.each do |seat|
        errors.add(:geometry, I18n.t("events.venue_seat_map_revision.errors.invalid_seat")) unless valid_seat?(seat, section_keys)
      end
    end

    def valid_seat?(seat, section_keys)
      allowed_keys = SEAT_KEYS + SEAT_FEATURE_KEYS
      seat.is_a?(Hash) && (seat.keys.sort == SEAT_KEYS.sort || seat.keys.sort == allowed_keys.sort) &&
        valid_key?(seat["key"]) && section_keys.include?(seat["section_key"]) &&
        valid_key?(seat["section_key"]) && valid_text?(seat["row"], maximum: 32) &&
        valid_text?(seat["label"], maximum: 32) && Events::EventSeat.valid_features?(seat.fetch("features", {})) &&
        coordinates_valid?(seat.values_at("x", "y"))
    end

    def valid_key?(value)
      value.is_a?(String) && value.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/)
    end

    def valid_text?(value, maximum:)
      value.is_a?(String) && value.present? && value.length <= maximum &&
        !value.match?(/[<>]/)
    end

    def coordinate?(value)
      value.is_a?(Integer) && value.between?(0, MAX_COORDINATE)
    end

    def published_revision_is_immutable
      return unless persisted? && attribute_in_database("status") == "published" && has_changes_to_save?

      errors.add(:base, I18n.t("events.venue_seat_map_revision.errors.published_immutable"))
    end

    def published_revision_has_timestamp
      errors.add(:published_at, I18n.t("events.venue_seat_map_revision.errors.published_timestamp_required")) if
        published? && published_at.blank?
    end
  end
end
