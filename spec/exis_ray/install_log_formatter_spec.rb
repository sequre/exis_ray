# frozen_string_literal: true

require "spec_helper"
require "stringio"

RSpec.describe "ExisRay.install_log_formatter" do
  let(:config) { ExisRay::Configuration.new }
  let(:io) { StringIO.new }
  let(:logger) { Logger.new(io) }

  before { allow(ExisRay).to receive(:configuration).and_return(config) }

  it "en modo texto envuelve el formatter y tapa lo que escribe la app" do
    config.log_format = :text

    ExisRay.install_log_formatter(logger)
    logger.info("token=SECRET")

    expect(logger.formatter).to be_a(ExisRay::SanitizingFormatter)
    expect(io.string).to include("token=[FILTERED]")
    expect(io.string).not_to include("SECRET")
  end

  it "en modo JSON pone el JsonFormatter, sin envolverlo" do
    config.log_format = :json

    ExisRay.install_log_formatter(logger)

    expect(logger.formatter).to be_an_instance_of(ExisRay::JsonFormatter)
  end

  it "no hace nada sin logger (Sidekiq sin logger)" do
    expect { ExisRay.install_log_formatter(nil) }.not_to raise_error
  end
end
