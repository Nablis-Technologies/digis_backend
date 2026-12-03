# frozen_string_literal: true

require "open3"
require "test_helper"

class PaymentProvidersBootTest < ActiveSupport::TestCase
  test "boots successfully when Chapa is enabled in the preview environment" do
    environment = {
      "RAILS_ENV" => "test",
      "RENDER_PREVIEW" => "true",
      "RENDER_PREVIEW_DATABASE_URL" => ENV.fetch("DATABASE_URL", "postgresql://localhost/digis_backend_test"),
      "CHAPA_ENABLED" => "true",
      "CHAPA_MODE" => "test",
      "CHAPA_SECRET_KEY" => "CHAPA_TEST_boot-test",
      "CHAPA_WEBHOOK_SECRET" => "webhook-secret",
      "FIL_ENDPOINT" => "https://storage.example.test",
      "FIL_REGION" => "us-east-1",
      "FIL_BUCKET" => "digis-test",
      "FIL_ACCESS_KEY" => "test-access-key",
      "FIL_SECRET_KEY" => "test-secret-key"
    }
    _stdout, stderr, status = Open3.capture3(
      environment,
      Rails.root.join("bin/rails").to_s,
      "runner",
      "puts 'booted'"
    )

    assert_predicate status, :success?, stderr
  end
end
