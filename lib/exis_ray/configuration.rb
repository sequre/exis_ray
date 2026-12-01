# frozen_string_literal: true

module ExisRay
  # Clase de configuración global para la gema.
  # Permite personalizar los headers de trazabilidad y definir las clases de la aplicación host
  # que la gema utilizará para gestionar el contexto (Current) y el reporte de errores (Reporter).
  class Configuration
    # @!attribute [rw] trace_header
    #   @return [String] La key del header HTTP (formato Rack) donde se buscará el Trace ID entrante.
    #   Por defecto es 'HTTP_X_AMZN_TRACE_ID'.
    attr_accessor :trace_header

    # @!attribute [rw] propagation_trace_header
    #   @return [String] La key del header HTTP que se enviará a otros servicios (formato estándar).
    #   Por defecto es 'X-Amzn-Trace-Id'.
    attr_accessor :propagation_trace_header

    # @!attribute [rw] reporter_class
    #   @return [String, Class, nil] El nombre de la clase de la aplicación host que hereda de {ExisRay::Reporter}.
    #   Se recomienda usar un String para evitar problemas de carga (autoloading) durante la inicialización.
    #   @example 'Choto'
    attr_accessor :reporter_class

    # @!attribute [rw] current_class
    #   @return [String, Class, nil] El nombre de la clase de la aplicación host que hereda de {ExisRay::Current}.
    #   Se utiliza para inyectar/leer user_id, isp_id y correlation_id.
    #   @example 'Current'
    attr_accessor :current_class

    # @!attribute [rw] log_format
    #   @return [Symbol] El formato en el que se emitirán los logs de la aplicación.
    #   Puede ser `:text` (comportamiento por defecto de Rails) o `:json` (formato estructurado).
    #   @example :json
    attr_accessor :log_format

    # @!attribute [rw] log_subscriber_class
    #   @return [String, nil] Nombre de la subclase de ExisRay::LogSubscriber de la app host.
    #   Usada para inyectar campos extra en cada log de request HTTP via `extra_fields`.
    #   Si es nil, se usa ExisRay::LogSubscriber directamente (sin campos extra).
    #   @example 'MyLogSubscriber'
    attr_accessor :log_subscriber_class

    # @!attribute [rw] service_version
    #   @return [String, nil] Versión del servicio. Equivale a `service.version` de OTel.
    #   Por defecto intenta leer `Rails.application.config.x.version` si Rails está disponible.
    #   @example '1.2.3'
    attr_accessor :service_version

    # @!attribute [rw] deployment_environment
    #   @return [String, nil] Entorno de despliegue. Equivale a `deployment.environment` de OTel.
    #   Por defecto lee `Rails.env` si Rails está disponible.
    #   @example 'production'
    attr_accessor :deployment_environment

    # @!attribute [rw] emit_legacy_exception_keys
    #   @return [Boolean] Si true, emite `error_class`/`error_message` junto a `exception.type`/`exception.message`.
    #   Default `true` durante la ventana de transición OTel v1.0. Setear a `false` cuando todos los
    #   consumers (dashboards, alertas, queries) hayan migrado a `exception.*` para reducir bytes
    #   y ruido en logs.
    #   Aplica a `ExisRay::LogSubscriber` (logs HTTP) y `ExisRay::TaskMonitor` (logs de tasks).
    #   @example false
    attr_accessor :emit_legacy_exception_keys

    # @!attribute [rw] emit_legacy_path_key
    #   @return [Boolean] Si true, `ExisRay::LogSubscriber` emite `path` (nombre legacy Wispro)
    #   junto a `url.path` (OTel v1.0). Default `true` durante la ventana de transición.
    #   Setear a `false` cuando los consumers (queries, dashboards, alertas) hayan migrado a
    #   `url.path` para reducir bytes y ruido en logs.
    #   Nota: `url.path` y `http_route` son semánticamente distintos (URL concreta vs template);
    #   coinciden como string solo en endpoints sin params — la dupe es esperada y no se elimina.
    #   @example false
    attr_accessor :emit_legacy_path_key

    # @!attribute [rw] filtered_keys
    #   @return [Array<String, Symbol>, nil] Claves que se tapan en el log, por nombre exacto y sin distinguir
    #   mayúsculas. Se suman al default ({ExisRay::LogSanitizer::DEFAULT_SENSITIVE}) (ADR-131).
    #   @example %w[data]
    attr_accessor :filtered_keys

    # @!attribute [rw] unfiltered_keys
    #   @return [Array<String, Symbol>, nil] Claves que el default tapa y este servicio necesita ver (falsos
    #   positivos de "contiene", p. ej. `author`), por nombre exacto y sin distinguir mayúsculas. No destapa una
    #   clave de {#filtered_keys} (ADR-131).
    #   @example %w[author max_tokens]
    attr_accessor :unfiltered_keys

    # @!attribute [rw] max_value_chars
    #   @return [Integer] Caracteres por valor string antes de recortarlo. No aplica al diagnóstico
    #   ({ExisRay::LogSanitizer::DIAGNOSTIC_KEYS}). Default 500.
    attr_accessor :max_value_chars

    # @!attribute [rw] max_array_items
    #   @return [Integer] Elementos por array antes de recortarlo. Default 100.
    attr_accessor :max_array_items

    # @!attribute [rw] max_line_bytes
    #   @return [Integer] Bytes por línea de log. Default 8192.
    attr_accessor :max_line_bytes

    # @!attribute [rw] max_traverse_bytes
    #   @return [Integer] Un string más grande que esto no se recorre ni se parsea: se reemplaza entero.
    #   Default 65536.
    attr_accessor :max_traverse_bytes

    # Inicializa la configuración con valores por defecto compatibles con AWS X-Ray.
    def initialize
      @trace_header = "HTTP_X_AMZN_TRACE_ID"
      @propagation_trace_header = "X-Amzn-Trace-Id"
      @reporter_class = nil
      @current_class = nil
      @log_format = :text
      @log_subscriber_class = nil
      @service_version = default_service_version
      @deployment_environment = default_deployment_environment
      @emit_legacy_exception_keys = true
      @emit_legacy_path_key = true
      @filtered_keys = nil
      @unfiltered_keys = nil
      @max_value_chars = 500
      @max_array_items = 100
      @max_line_bytes = 8192
      @max_traverse_bytes = 65_536
    end

    # Lee la versión del servicio desde la configuración de Rails.
    # Busca primero en `config.version` (atributo directo) y luego en `config.x.version`
    # (custom config namespace). Retorna nil si ninguno está definido.
    #
    # @return [String, nil]
    def default_service_version
      return unless defined?(Rails) && Rails.application&.config

      config = Rails.application.config

      # Primero: config.version (atributo directo definido en Application)
      version = config.version if config.respond_to?(:version)
      return version.to_s if version.present?

      # Fallback: config.x.version (custom config namespace)
      if config.respond_to?(:x) && config.x.respond_to?(:version)
        x_version = config.x.version
        return x_version.to_s if x_version.present?
      end

      nil
    rescue StandardError
      nil
    end

    def default_deployment_environment
      return unless defined?(Rails) && Rails.respond_to?(:env)

      Rails.env.to_s
    end

    # Indica si la aplicación está configurada para emitir logs en formato estructurado (JSON).
    #
    # @return [Boolean] `true` si `log_format` es `:json`, `false` en caso contrario.
    def json_logs?
      @log_format == :json
    end
  end
end
