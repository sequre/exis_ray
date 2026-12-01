# frozen_string_literal: true

require "delegate"
require "logger"

module ExisRay
  # Formatter del modo texto (ADR-131): envuelve el formatter que ya tiene el logger (el de Rails, el de
  # Sidekiq) y le pasa el mensaje tapado y limitado. El formato de salida es el del formatter envuelto, así
  # que lo que ven las apps no cambia, salvo lo tapado o recortado.
  #
  # Todo lo demás (tags de `ActiveSupport::TaggedLogging`, por ejemplo) se delega al formatter envuelto.
  class SanitizingFormatter < SimpleDelegator
    # Envuelve el formatter de cada logger (y de cada logger de un `ActiveSupport::BroadcastLogger`), una sola
    # vez.
    #
    # @param logger [Logger, nil]
    # @return [void]
    def self.install(logger)
      return if logger.nil?

      targets = logger.respond_to?(:broadcasts) ? logger.broadcasts : [logger]
      targets.each do |target|
        next if target.formatter.is_a?(self)

        target.formatter = new(target.formatter || ::Logger::Formatter.new)
      end
    end

    # @return [String] la línea del formatter envuelto, con el mensaje tapado y limitado.
    def call(severity, time, progname, msg)
      __getobj__.call(severity, time, progname, sanitize(msg))
    rescue StandardError, SystemStackError => e
      __getobj__.call(severity, time, progname, "filter_error=#{e.class.name}")
    end

    # `ActiveSupport::TaggedLogging#tagged` sin bloque clona el formatter. El `initialize_clone` de `Delegator` le
    # pasa `freeze:` al clon del envuelto, y `Proc#clone` no lo acepta (Ruby 3.4): con un formatter `proc`, el
    # `tagged` de la app levantaba `ArgumentError`.
    #
    # @param other [SanitizingFormatter]
    # @return [void]
    def initialize_clone(other, **)
      __setobj__(other.__getobj__.clone)
    end

    private

    def sanitize(msg)
      sanitizer = ExisRay::LogSanitizer.new(ExisRay.configuration)
      clean = case msg
              when String then sanitizer.call(msg)
              when Exception then sanitizer.call("#{msg.message} (#{msg.class})\n#{(msg.backtrace || []).join("\n")}")
              else sanitizer.call(msg)
              end
      limit(clean)
    end

    # Tope de {Configuration#max_line_bytes}: recorta el texto en un borde UTF-8 válido.
    def limit(msg)
      max = ExisRay.configuration.max_line_bytes
      text = msg.is_a?(String) ? msg : msg.inspect
      return msg if text.bytesize <= max

      "#{text.byteslice(0, max - 64).scrub("")}…[TRUNCATED size=#{text.bytesize}]"
    end
  end
end
