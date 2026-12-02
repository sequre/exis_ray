# frozen_string_literal: true

require "json"

module ExisRay
  # Tapa lo sensible y limita el tamaño de un mensaje de log, antes de escribirlo (ADR-131).
  #
  # Es el único lugar que decide qué se tapa: lo usan {JsonFormatter} y {SanitizingFormatter}.
  # No muta lo que recibe: devuelve una copia.
  #
  # Qué se tapa:
  # - una clave de un Hash que coincide (ver {#sensitive?}): su valor entero, aunque sea un Hash o un Array;
  # - dentro de un string, `CLAVE=VALOR`, `CLAVE: VALOR` y `CLAVE => VALOR` con una clave que coincide, y el
  #   valor de `Bearer`/`Basic`, y la clave de una URL `esquema://usuario:clave@host`;
  # - un string con JSON adentro se parsea, se tapa y se vuelve a escribir como string.
  #
  # Límites, después de tapar: {Configuration#max_value_chars} por string (salvo las claves de
  # {DIAGNOSTIC_KEYS}), {Configuration#max_array_items} por array, y un string de más de
  # {Configuration#max_traverse_bytes} se reemplaza entero sin recorrerlo. El tope por línea lo aplica cada
  # formatter, porque depende de cómo escribe la línea.
  class LogSanitizer
    # Marcador de un valor tapado.
    FILTERED = "[FILTERED]"

    # El default de qué se tapa, por "contiene": el de exis_ray 0.11.1 más lo que tapaban bug_bunny y docker-swarm
    # antes de delegarle el filtro a exis_ray (ADR-131), así ningún servicio pierde protección al actualizar.
    # `[_-]` porque una clave puede venir como header (`X-Api-Key`) o como símbolo (`api_key`). El `data` de
    # docker-swarm no está: es un falso positivo en casi todo, y lo declara cada servicio en `filtered_keys`.
    DEFAULT_SENSITIVE = /password|pass|passwd|secret|token|api[_-]key|auth|credential|private[_-]key|csrf|session[_-]id/i

    # El valor de un `CLAVE=VALOR` con clave sensible, entero: entre comillas, un `{…}` o `[…]` balanceado (un
    # `Hash#inspect`), o hasta un espacio (sin cortar en `,` ni `&`: tapa de más antes que dejar ver una parte).
    # Puede llevar adelante el esquema de un header `Authorization` (`Token abc`).
    SENSITIVE_VALUE = <<~'REGEX'
      (?<value>
        (?:(?:bearer|basic|token|digest)\s+)?
        (?:"(?:[^"\\]|\\.)*+"
        |'(?:[^'\\]|\\.)*+'
        |(?<brace>\{(?:[^{}]++|\g<brace>)*+\})
        |(?<bracket>\[(?:[^\[\]]++|\g<bracket>)*+\])
        |["'{\[]?[^\s"'}\]]+)
      )
    REGEX

    # Un string que es entero una asignación `NOMBRE=valor` (el nombre sin espacios), como un elemento del `Env` de
    # Docker. Con un nombre sensible se tapa hasta el final: el valor puede tener espacios o varias líneas (una
    # clave PEM). Es la regla que tenía `docker-swarm` antes de delegar el filtro en exis_ray (ADR-131).
    ASSIGNMENT = /\A(?<key>[^=\s]+)=/

    # Lo que tiene que aparecer en el texto para que un `CLAVE=VALOR` o {AUTH_SCHEME} puedan coincidir.
    KV_ANCHOR = /=|:/
    AUTH_ANCHOR = /bearer|basic/i

    # Credenciales de un header `Authorization` escritas como texto.
    AUTH_SCHEME = %r{\b(?<scheme>Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+}i

    # Credenciales en una URL (`esquema://usuario:clave@host`): se tapa la clave, hasta la última `@` antes del
    # host (una `@` sin codificar en la clave no la corta). Una `/` sin codificar en la clave no se ve: esa URL ya
    # es inválida.
    URL_CREDENTIALS = %r{(?<prefix>\b[a-z][a-z0-9+.-]*://[^\s:/@]*:)[^\s/]+@}i

    # El diagnóstico de la línea: no se recorta a {Configuration#max_value_chars}, y cuando la línea pasa de
    # {Configuration#max_line_bytes} se recorta último, conservando el principio, en este orden. El primero se
    # lleva todo el exceso: el mensaje va antes que el stacktrace porque suele ser el grande y su principio
    # alcanza; el stacktrace es chico (20 frames) y recortado primero desaparecía entero (medido con un rechazo
    # de AFIP de 8 KB). `event` va al final: identifica la línea.
    DIAGNOSTIC_KEYS = %w[body message error_message exception.message exception.stacktrace event].freeze

    # Profundidad y cantidad de nodos que se recorren; lo que pasa se reemplaza por un marcador.
    MAX_DEPTH = 20
    MAX_NODES = 10_000

    # @param config [ExisRay::Configuration]
    def initialize(config = ExisRay.configuration)
      @config = config
      @keys = Set.new(Array(config.filtered_keys).map { |key| key.to_s.downcase })
      @unfiltered = Set.new(Array(config.unfiltered_keys).map { |key| key.to_s.downcase })
      @key_value = self.class.key_value_regex(@keys, @unfiltered)
      @nodes = 0
    end

    # @param obj [Object] el mensaje o un valor del mensaje.
    # @return [Object] una copia con lo sensible tapado y los límites aplicados.
    def call(obj)
      @nodes = 0
      walk(obj, nil, 0)
    end

    # Recorta un texto a `bytes` en un borde UTF-8 válido y le agrega el marcador con el tamaño original.
    #
    # @param text [String]
    # @param bytes [Integer]
    # @return [String]
    def self.truncate_bytes(text, bytes)
      "#{text.byteslice(0, [bytes, 0].max).scrub("")}…[TRUNCATED size=#{text.bytesize}]"
    end

    # `CLAVE=VALOR`, `CLAVE: VALOR` o `CLAVE => VALOR` en texto, con una clave que {#sensitive?} taparía: la misma
    # regla (lista del servicio exacta, o el default por "contiene" salvo `unfiltered_keys`), escrita como regex
    # para buscarla en el texto. La clave puede ir entre comillas o corchetes (`"password" => x`,
    # `user[password]=x`), empieza en el borde de una palabra y se toma entera sin volver atrás (`*+`), así el costo
    # es lineal.
    #
    # Se compila una vez por combinación de listas: compilarla en cada línea costaba 0,02 ms (medido).
    #
    # @param keys [Set<String>] `filtered_keys`, en minúsculas.
    # @param unfiltered [Set<String>] `unfiltered_keys`, en minúsculas.
    # @return [Regexp]
    def self.key_value_regex(keys, unfiltered)
      @key_value_regexes ||= {}
      @key_value_regexes[[keys.sort, unfiltered.sort]] ||= build_key_value_regex(keys, unfiltered)
    end

    def self.build_key_value_regex(keys, unfiltered_keys)
      word_end = "(?![\\w.-])"
      exact = ->(names) { names.map { |name| Regexp.escape(name) }.join("|") }
      by_service = keys.empty? ? nil : "(?:#{exact.call(keys)})#{word_end}"
      unfiltered = unfiltered_keys.empty? ? "" : "(?!(?:#{exact.call(unfiltered_keys)})#{word_end})"
      by_default = "#{unfiltered}(?=[\\w.-]*?(?:#{DEFAULT_SENSITIVE.source}))\\w[\\w.-]*+"
      key = [by_service, by_default].compact.join("|")
      Regexp.new(<<~REGEX, Regexp::IGNORECASE | Regexp::EXTENDED)
        (?<![\\w.-])(?<key>#{key})(?<close>["'\\]]?)
        (?<sep>\\s*(?:=>|=|:)\\s*)
        #{SENSITIVE_VALUE}
      REGEX
    end
    private_class_method :build_key_value_regex

    # @param key [String, Symbol]
    # @return [Boolean] true si la clave se tapa: por nombre exacto en la lista del servicio, o por el default,
    #   salvo que el servicio la haya destapado con `unfiltered_keys`.
    def sensitive?(key)
      name = key.to_s.downcase
      return true if @keys.include?(name)
      return false if @unfiltered.include?(name)

      name.match?(DEFAULT_SENSITIVE)
    end

    # Tapa `CLAVE=VALOR` y credenciales de `Authorization` dentro de un string.
    #
    # @param text [String]
    # @return [String]
    def sanitize_text(text)
      text = text.scrub
      assignment = text.match(ASSIGNMENT)
      return "#{assignment[:key]}=#{FILTERED}" if assignment && sensitive?(assignment[:key])

      # Cada pasada se saltea si su ancla no está: buscar un literal es mucho más barato que recorrer la regex.
      text = text.gsub(AUTH_SCHEME) { "#{Regexp.last_match[:scheme]} #{FILTERED}" } if text.match?(AUTH_ANCHOR)
      text = text.gsub(URL_CREDENTIALS) { "#{Regexp.last_match[:prefix]}#{FILTERED}@" } if text.include?("://")
      mask_key_values(text)
    end

    private

    # Tapa el valor de cada `CLAVE=VALOR` con clave sensible. La regex sólo coincide con claves sensibles, así que
    # una clave que no lo es no consume nada y no se come el par que la sigue (`failed: token: x`).
    def mask_key_values(text)
      return text unless text.match?(KV_ANCHOR)

      text.gsub(@key_value) do
        match = Regexp.last_match
        "#{match[:key]}#{match[:close]}#{match[:sep]}#{FILTERED}"
      end
    end

    def walk(obj, key, depth)
      @nodes += 1
      return "[TRUNCATED nodes]" if @nodes > MAX_NODES
      return "[TRUNCATED depth]" if depth > MAX_DEPTH

      case obj
      when Hash then walk_hash(obj, depth)
      when Array then walk_array(obj, key, depth)
      when String then walk_string(obj, key, depth)
      when Symbol then walk_string(obj.to_s, key, depth)
      when Numeric, TrueClass, FalseClass, NilClass then obj
      else walk_object(obj, key, depth)
      end
    end

    def walk_hash(hash, depth)
      hash.each_with_object({}) do |(key, value), result|
        result[key] = sensitive?(key) ? FILTERED : walk(value, key, depth + 1)
      end
    end

    def walk_array(array, key, depth)
      max = @config.max_array_items
      items = array.first(max).map { |element| walk(element, key, depth + 1) }
      items << "[TRUNCATED count=#{array.size}]" if array.size > max
      items
    end

    # Un string de más de {Configuration#max_traverse_bytes} no se recorre: se reemplaza entero, salvo el
    # diagnóstico, que se recorta por el principio y se tapa.
    def walk_string(str, key, depth)
      str = to_utf8(str)
      if str.bytesize > @config.max_traverse_bytes
        return "[TOO_LARGE size=#{str.bytesize}]" unless untruncated?(key)

        return sanitize_text(self.class.truncate_bytes(str, @config.max_traverse_bytes))
      end

      embedded = parse_json(str)
      return JSON.generate(walk(embedded, key, depth + 1)) unless embedded.nil?

      truncate(sanitize_text(str), key)
    end

    # Objetos que no son Hash/Array/String: se pasan a su forma de datos y se recorren igual.
    def walk_object(obj, key, depth)
      data = if obj.respond_to?(:to_unsafe_h) then obj.to_unsafe_h
             elsif obj.is_a?(Struct) then obj.to_h
             elsif obj.respond_to?(:as_json) then obj.as_json
             else obj.to_s
             end
      walk(data, key, depth + 1)
    end

    # Un string en otra codificación se pasa a UTF-8 (lo que no se puede convertir queda como `?`): si no, recortarlo
    # o escribirlo junto al resto de la línea levanta `Encoding::CompatibilityError`.
    def to_utf8(str)
      return str if str.encoding == Encoding::UTF_8

      str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "?")
    end

    # @return [Hash, Array, nil] el JSON de un string que lo es entero; nil si no.
    def parse_json(str)
      stripped = str.lstrip
      return unless stripped.start_with?("{", "[")

      parsed = JSON.parse(stripped)
      parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : nil
    rescue JSON::ParserError
      nil
    end

    def truncate(str, key)
      return str if untruncated?(key)

      max = @config.max_value_chars
      str.length > max ? "#{str[0, max]}…[TRUNCATED size=#{str.length}]" : str
    end

    # El mensaje entero (clave nil) tampoco se recorta acá: lo limita el tope de línea.
    def untruncated?(key)
      key.nil? || DIAGNOSTIC_KEYS.include?(key.to_s)
    end
  end
end
