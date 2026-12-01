# frozen_string_literal: true

require "spec_helper"

RSpec.describe ExisRay::LogSanitizer do
  subject(:sanitizer) { described_class.new(config) }

  let(:config) { ExisRay::Configuration.new }

  describe "con el default (sin filtered_keys)" do
    it "tapa claves sensibles en el nivel raíz" do
      result = sanitizer.call({ user: "gabriel", password: "secret" })

      expect(result).to eq({ user: "gabriel", password: "[FILTERED]" })
    end

    it "tapa claves sensibles en hashes anidados" do
      result = sanitizer.call({ db: { host: "localhost", token: "abc123" } })

      expect(result).to eq({ db: { host: "localhost", token: "[FILTERED]" } })
    end

    it "tapa claves sensibles dentro de arrays de hashes" do
      result = sanitizer.call({ users: [{ name: "gabriel", password: "secret" }, { name: "ana", password: "other" }] })

      expect(result[:users]).to eq([{ name: "gabriel", password: "[FILTERED]" }, { name: "ana", password: "[FILTERED]" }])
    end

    it "tapa entero el valor de una clave sensible, aunque sea un array" do
      expect(sanitizer.call({ tokens: %w[abc def] })).to eq({ tokens: "[FILTERED]" })
    end

    it "no altera valores no sensibles en arrays" do
      expect(sanitizer.call({ tags: %w[admin active] })).to eq({ tags: %w[admin active] })
    end
  end
end
