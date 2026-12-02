# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "active_support/tagged_logging"
require "active_support/broadcast_logger"

RSpec.describe ExisRay::SanitizingFormatter do
  subject(:formatter) { described_class.new(inner) }

  let(:inner) { proc { |severity, _time, _progname, msg| "#{severity} #{msg}\n" } }
  let(:time) { Time.utc(2026, 12, 1) }
  let(:config) { ExisRay::Configuration.new }

  before { allow(ExisRay).to receive(:configuration).and_return(config) }

  def error_with(message, backtrace)
    RuntimeError.new(message).tap { |error| error.set_backtrace(backtrace) }
  end

  describe "#call" do
    it "tapa el mensaje y deja el formato del formatter envuelto" do
      expect(formatter.call("INFO", time, nil, "login token=SECRET")).to eq("INFO login token=[FILTERED]\n")
    end

    it "escribe el backtrace entero de una excepción" do
      error = error_with("boom", Array.new(40) { |i| "app/x.rb:#{i}" })

      line = formatter.call("ERROR", time, nil, error)

      expect(line).to include("boom (RuntimeError)", "app/x.rb:39")
      expect(line).not_to include("TRUNCATED")
    end

    it "tapa un secreto en el mensaje de una excepción" do
      line = formatter.call("ERROR", time, nil, error_with("auth failed password=SECRET", []))

      expect(line).not_to include("SECRET")
    end

    it "tapa un Hash" do
      inspecting = described_class.new(proc { |_s, _t, _p, msg| "#{msg.inspect}\n" })

      expect(inspecting.call("INFO", time, nil, { password: "S" })).not_to include('"S"')
    end

    it "recorta la línea que sale, con el prefijo del formatter, en un borde UTF-8 válido (F5)" do
      prefixed = described_class.new(proc { |_s, _t, _p, msg| "#{"P" * 200} #{msg}\n" })

      line = prefixed.call("INFO", time, nil, "ñ" * 10_000)

      expect(line).to be_valid_encoding
      expect(line).to end_with("…[TRUNCATED size=#{200 + 1 + 20_000 + 1}]\n")
      expect(line.bytesize).to be <= 8192
    end

    it "no falla con un max_line_bytes menor al marcador (F13)" do
      config.max_line_bytes = 32

      expect(formatter.call("INFO", time, nil, "x" * 100)).to start_with("…[TRUNCATED size=")
    end

    it "si tapar falla, escribe filter_error y nunca el mensaje" do
      allow(ExisRay::LogSanitizer).to receive(:new).and_raise(RuntimeError)

      expect(formatter.call("INFO", time, nil, "token=SECRET")).to eq("INFO filter_error=RuntimeError\n")
    end
  end

  describe ".install" do
    it "envuelve cada logger de un BroadcastLogger, una sola vez" do
      loggers = [Logger.new(StringIO.new), Logger.new(StringIO.new)]
      broadcast = ActiveSupport::BroadcastLogger.new(*loggers)

      2.times { described_class.install(broadcast) }

      loggers.each do |logger|
        expect(logger.formatter).to be_a(described_class)
        expect(logger.formatter.__getobj__).not_to be_a(described_class)
      end
    end

    it "conserva los tags de TaggedLogging, con y sin bloque, también con un formatter proc" do
      io = StringIO.new
      base = Logger.new(io)
      base.formatter = proc { |_s, _t, _p, msg| "#{msg}\n" }
      logger = ActiveSupport::TaggedLogging.new(base)

      described_class.install(logger)
      logger.tagged("T1") { logger.info("token=S") }
      logger.tagged("T2").info("x")

      expect(io.string).to eq("[T1] token=[FILTERED]\n[T2] x\n")
    end
  end
end
