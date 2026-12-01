# frozen_string_literal: true

require "logger"
require "json"
require "active_support/tagged_logging"

module ExisRay
  # Formateador global que intercepta todos los logs de la aplicación y los emite en formato JSON.
  #
  # Esta clase hereda de `Logger::Formatter` y tiene la responsabilidad unificada
  # de estandarizar la salida para peticiones HTTP (procesadas previamente vía Lograge),
  # trabajos en segundo plano (Sidekiq), tareas programadas (Rake/Cron) y cualquier
  # mensaje arbitrario enviado explícitamente a `Rails.logger`.
  #
  # Automáticamente inyecta el contexto de trazabilidad ({ExisRay::Tracer})
  # y el contexto de negocio ({ExisRay::Current}) en cada línea de log.
  class JsonFormatter < ::Logger::Formatter
    # Solución al NoMethodError: Garantiza que el formateador sea compatible
    # con el wrapper de ActiveSupport::TaggedLogging de Rails.
    include ActiveSupport::TaggedLogging::Formatter if defined?(ActiveSupport::TaggedLogging::Formatter)

    # Detecta si un string comienza con al menos un par key=value.
    KV_DETECT_RE = /\A\w+=/

    # Extrae pares key=value de un string. Soporta valores entre comillas dobles/simples
    # o valores sin comillas que se extienden hasta el próximo token key= o fin de string.
    KV_PARSE_RE  = /(\w+)=("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|(?:(?!\s+\w+=).)+)/

    # Claves que pone exis_ray y nunca se recortan para cumplir el tope de línea: identifican la línea y su
    # traza. También son las que quedan si tapar falla.
    CONTEXT_KEYS = %w[time level severity_number service service_version deployment_environment request_id
                      root_id trace_id sidekiq_job task source user_id isp_id correlation_id tags].freeze

    # Claves que se recortan por último para cumplir el tope de línea, conservando el principio: el diagnóstico.
    # Nunca se reemplazan enteras. El orden es el del recorte, y el primero se lleva todo el exceso: el mensaje va
    # antes que el stacktrace porque suele ser el grande y su principio alcanza; el stacktrace es chico (20 frames)
    # y recortado primero desaparecía entero (medido con un rechazo de AFIP de 8 KB). `event` va al final.
    DIAGNOSTIC_KEYS = %w[body message error_message exception.message exception.stacktrace event].freeze

    # Mapeo de severity_text OTel a SeverityNumber del Log Data Model.
    # https://opentelemetry.io/docs/specs/otel/log/data-model/#field-severitynumber
    SEVERITY_NUMBER = {
      "DEBUG" => 5,
      "INFO" => 9,
      "WARN" => 13,
      "ERROR" => 17,
      "FATAL" => 21
    }.freeze

    # Procesa un mensaje de log y lo formatea como una cadena estructurada en JSON.
    #
    # @param severity [String] El nivel de severidad del log (ej. "INFO", "ERROR", "DEBUG").
    # @param timestamp [Time] La marca de tiempo en la que se generó el log.
    # @param _progname [String, nil] El nombre del programa o aplicación (ignorado aquí).
    # @param msg [String, Hash, Object] El mensaje a registrar. Puede ser un Hash (inyectado por Lograge) o un String.
    # @return [String] Una cadena en formato JSON terminada con un salto de línea (\n).
    def call(severity, timestamp, _progname, msg)
      context = build_context(severity, timestamp)
      payload = context.dup
      sanitizer = ExisRay::LogSanitizer.new(ExisRay.configuration)
      inject_log_fields(payload, sanitizer)
      process_message(payload, msg, sanitizer)

      limit_line(normalize_keys(payload))
    rescue StandardError, SystemStackError => e
      fallback_message(context, severity, timestamp, e)
    end

    private

    # Lo que exis_ray pone en toda línea: tiempo, nivel, servicio, traza y negocio. No pasa por el sanitizer.
    #
    # @return [Hash]
    def build_context(severity, timestamp)
      context = {
        time: timestamp&.utc&.iso8601 || Time.now.utc.iso8601,
        level: severity,
        severity_number: SEVERITY_NUMBER[severity],
        service: ExisRay::Tracer.service_name,
        service_version: service_version,
        deployment_environment: deployment_environment
      }
      inject_tracer_context(context)
      inject_business_context(context)
      inject_current_tags(context)
      context
    end

    # Escribe la línea con el tope de {Configuration#max_line_bytes}, sin romper el JSON: reemplaza primero los
    # campos más grandes que no son de contexto ni de diagnóstico, después recorta los de diagnóstico, y si
    # aun así no entra, deja el contexto con `truncated`.
    #
    # @param payload [Hash{String => Object}]
    # @return [String]
    def limit_line(payload)
      max = ExisRay.configuration.max_line_bytes
      line = generate(payload)
      return line if line.bytesize <= max

      replace_largest_fields(payload, max)
      shrink_diagnostic_fields(payload, max)
      line = generate(payload)
      return line if line.bytesize <= max

      generate(payload.slice(*CONTEXT_KEYS).merge("truncated" => true))
    end

    def replace_largest_fields(payload, max)
      sizes = (payload.keys - CONTEXT_KEYS - DIAGNOSTIC_KEYS).to_h { |key| [key, generate_value(payload[key]).bytesize] }
      total = generate(payload).bytesize
      sizes.sort_by { |_, size| -size }.each do |key, size|
        break if total <= max

        marker = "[TRUNCATED size=#{size}]"
        next if marker.bytesize + 2 >= size

        payload[key] = marker
        total -= size - (marker.bytesize + 2)
      end
    end

    def shrink_diagnostic_fields(payload, max)
      (DIAGNOSTIC_KEYS & payload.keys).each do |key|
        excess = generate(payload).bytesize - max
        break if excess <= 0

        value = payload[key].is_a?(String) ? payload[key] : generate_value(payload[key])
        keep = [value.bytesize - excess - 64, 0].max
        payload[key] = "#{value.byteslice(0, keep).scrub("")}…[TRUNCATED size=#{value.bytesize}]"
      end
    end

    def generate(payload)
      "#{JSON.generate(payload, { ascii_only: false })}\n"
    end

    def generate_value(value)
      JSON.generate(value, { ascii_only: false })
    end

    # Normaliza todas las claves del payload a strings y deduplica con precedencia
    # "última inserción gana" (developer payload pisa contexto canónico inyectado
    # antes, igual que `log_fields`). Previene el warning `duplicate key` que `json`
    # emite cuando coexisten `:task` (Symbol, vía Tracer) y `"task"` (String, vía
    # KV string developer) — `json` 3.0 lo va a transformar en error.
    #
    # @param payload [Hash]
    # @return [Hash{String => Object}]
    def normalize_keys(payload)
      payload.each_with_object({}) do |(key, value), result|
        next if value.nil?

        result[key.to_s] = value
      end
    end

    # @return [String, nil]
    def service_version
      ExisRay.configuration.service_version
    end

    # @return [String, nil]
    def deployment_environment
      ExisRay.configuration.deployment_environment
    end

    # La línea cuando tapar o escribir falla: el contexto y `filter_error`, nunca el mensaje (ADR-131).
    # Nunca lanza una excepción.
    #
    # @param context [Hash, nil] el contexto ya armado, si se llegó a armar.
    # @param severity [String]
    # @param timestamp [Time]
    # @param error [Exception]
    # @return [String]
    def fallback_message(context, severity, timestamp, error)
      base = context || { time: timestamp&.utc&.iso8601 || Time.now.utc.iso8601, level: severity }
      generate(normalize_keys(base).slice(*CONTEXT_KEYS).merge("filter_error" => error.class.name))
    rescue StandardError
      "#{JSON.generate({ time: Time.now.utc.iso8601, level: severity, filter_error: "log_error" })}\n"
    end

    # Inyecta los identificadores de trazabilidad distribuida en el payload.
    #
    # @param payload [Hash] El diccionario del log donde se insertarán los datos.
    # @return [void]
    def inject_tracer_context(payload)
      # `request_id` (UUID v4 de Rails) tiene distinto ciclo de vida que
      # `root_id` (formato X-Ray). Se emite fuera del guard de `root_id`:
      # un servicio puede querer correlación por request_id aunque no haya
      # trace context activo. Ver issue #9 (Gap C).
      payload[:request_id] = ExisRay::Tracer.request_id if ExisRay::Tracer.request_id

      return unless ExisRay::Tracer.root_id

      payload[:root_id]  = ExisRay::Tracer.root_id
      payload[:trace_id] = ExisRay::Tracer.trace_id if ExisRay::Tracer.trace_id
      payload[:sidekiq_job] = ExisRay::Tracer.sidekiq_job if ExisRay::Tracer.sidekiq_job
      payload[:task] = ExisRay::Tracer.task if ExisRay::Tracer.task
      payload[:source] = ExisRay::Tracer.source if ExisRay::Tracer.source
    end

    # Inyecta el contexto de negocio (ID de usuario, ISP, ID de correlación) en el payload.
    #
    # @param payload [Hash] El diccionario del log donde se insertarán los datos.
    # @return [void]
    def inject_business_context(payload)
      curr = ExisRay.current_class
      return unless curr

      payload[:user_id] = curr.user_id if curr.respond_to?(:user_id) && !curr.user_id.nil?
      payload[:isp_id]  = curr.isp_id  if curr.respond_to?(:isp_id)  && !curr.isp_id.nil?

      payload[:correlation_id] = curr.correlation_id if curr.respond_to?(:correlation_id) && curr.correlation_id
    end

    # Mergea el resultado de `Current.log_fields` al payload, tapado por el sanitizer. Si la subclass del host
    # overrideó el hook y revienta, el error se traga: logging nunca debe afectar el flujo principal.
    #
    # @param payload [Hash]
    # @param sanitizer [ExisRay::LogSanitizer]
    # @return [void]
    def inject_log_fields(payload, sanitizer)
      curr = ExisRay.current_class
      return unless curr.respond_to?(:log_fields)

      fields = begin
        curr.log_fields
      rescue StandardError
        nil
      end
      return if fields.nil? || fields.empty?

      payload.merge!(sanitizer.call(cast_deep(fields)))
    end

    # Inyecta cualquier etiqueta nativa (tags) de Rails que esté presente en el hilo actual.
    #
    # @param payload [Hash] El diccionario base del log.
    # @return [void]
    def inject_current_tags(payload)
      return unless respond_to?(:current_tags) && current_tags.any?

      payload[:tags] = current_tags
    end

    # Procesa el cuerpo del mensaje recibido y lo fusiona con el payload.
    #
    # Si el mensaje es un `Hash` (como el que nos pasará Lograge para peticiones HTTP),
    # se hace un merge directo. Si es un String con formato key=value (ej: "event=foo bar=baz"),
    # se parsea y los campos se elevan al nivel raíz del JSON. Valores con espacios deben estar
    # entre comillas (ej: message="algo salió mal"). Si el String no sigue ese formato, se asigna
    # a la clave `:body` (OpenTelemetry log body).
    #
    # Todo lo que viene del mensaje pasa por el sanitizer.
    #
    # @param payload [Hash] El diccionario base del log.
    # @param msg [String, Hash, Object] El mensaje original recibido por el logger.
    # @param sanitizer [ExisRay::LogSanitizer]
    # @return [void]
    def process_message(payload, msg, sanitizer)
      if msg.is_a?(Hash)
        payload.merge!(sanitizer.call(cast_deep(msg)))
      elsif msg.is_a?(String) && kv_string?(msg)
        parsed = parse_kv_string(msg)
        parsed.empty? ? payload[:body] = sanitizer.call(msg) : payload.merge!(sanitizer.call(parsed))
      else
        payload[:body] = sanitizer.call(msg.to_s)
      end
    end

    # Determina si un string tiene formato key=value.
    # Considera que hay formato kv si el string comienza con `word=`.
    #
    # @param str [String]
    # @return [Boolean]
    def kv_string?(str)
      str.match?(KV_DETECT_RE)
    end

    # Parsea un string con formato key=value y retorna un Hash.
    # Soporta valores con espacios si están entre comillas dobles o simples.
    # Intenta convertir valores numéricos a Float o Integer automáticamente.
    # Usa strings como claves para evitar memory leaks por symbols.
    #
    # @param str [String]
    # @return [Hash]
    def parse_kv_string(str)
      result = {}
      str.scan(KV_PARSE_RE) do |key, value|
        val = if value.start_with?('"', "'")
                value[1..-2].to_s.gsub("\\#{value[0]}", value[0])
              else
                value.strip
              end

        result[key] = cast_value(key, val)
      end
      result
    end

    # Castea a número o a objeto JSON los strings de un Hash o un Array, recursivamente (lo que hacía el filtro
    # de 0.11.1 al recorrer el mensaje).
    #
    # Con los mismos topes de profundidad y de nodos que el sanitizer: lo que pasa se deja sin castear, y lo
    # recorta el sanitizer después. El presupuesto va como argumento porque el formatter se comparte entre hilos.
    #
    # @param obj [Object]
    # @param key [String, Symbol, nil]
    # @param depth [Integer]
    # @param budget [Array<Integer>] nodos que quedan por recorrer, compartido por toda la recursión.
    # @return [Object]
    def cast_deep(obj, key = nil, depth = 0, budget = [ExisRay::LogSanitizer::MAX_NODES])
      budget[0] -= 1
      return obj if depth > ExisRay::LogSanitizer::MAX_DEPTH || budget[0].negative?

      case obj
      when Hash then obj.to_h { |k, v| [k, cast_deep(v, k, depth + 1, budget)] }
      when Array then obj.map { |element| cast_deep(element, key, depth + 1, budget) }
      when String then cast_value(key, obj)
      else obj
      end
    end

    # Castea el valor de un par `clave=valor` a número o a objeto JSON si corresponde. Qué se tapa lo decide
    # el sanitizer después.
    #
    # @param _key [String, Symbol]
    # @param value [Object]
    # @return [Object]
    def cast_value(_key, value)
      case value
      when /\A\d+\z/ then value.to_i
      when /\A\d+\.\d+\z/ then value.to_f
      else try_parse_json(value)
      end
    end

    # Intenta parsear un string como JSON si parece un objeto o array.
    # Permite que valores como queue_opts={"exclusive":false} se emitan como
    # objetos JSON en lugar de strings escapados.
    #
    # @param value [Object]
    # @return [Object] El objeto parseado o el valor original si no es JSON válido.
    def try_parse_json(value)
      return value unless value.is_a?(String) && (value.start_with?("{") || value.start_with?("["))

      JSON.parse(value)
    rescue JSON::ParserError
      value
    end
  end
end
