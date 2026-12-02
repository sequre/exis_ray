# frozen_string_literal: true

require "spec_helper"
require "action_controller/metal/strong_parameters"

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

  describe "#sensitive? con la lista del servicio (filtered_keys / unfiltered_keys)" do
    it "tapa una clave de filtered_keys sin distinguir mayúsculas" do
      config.filtered_keys = %w[data]

      expect(sanitizer.call({ data: { x: 1 }, "DATA" => "y" })).to eq({ data: "[FILTERED]", "DATA" => "[FILTERED]" })
    end

    it "aplica filtered_keys por nombre exacto, no por 'contiene'" do
      config.filtered_keys = %w[data]

      expect(sanitizer.call({ metadata: "m", data_id: 5 })).to eq({ metadata: "m", data_id: 5 })
    end

    it "no destapa con unfiltered_keys una clave que el servicio pidió tapar" do
      config.filtered_keys = %w[author]
      config.unfiltered_keys = %w[author]

      expect(sanitizer.call({ author: "x" })).to eq({ author: "[FILTERED]" })
    end

    it "destapa con unfiltered_keys sólo la clave exacta" do
      config.unfiltered_keys = %w[author]

      expect(sanitizer.call({ author: "Ana", author_token: "t" })).to eq({ author: "Ana", author_token: "[FILTERED]" })
    end

    it "normaliza las claves configuradas (Symbol, mayúsculas)" do
      config.filtered_keys = [:Data]

      expect(sanitizer.call({ "data" => "s" })).to eq({ "data" => "[FILTERED]" })
    end

    it "decide igual dentro de un string que en un Hash" do
      expect(sanitizer.sanitize_text("author: Ana")).to eq("author: [FILTERED]")

      config.unfiltered_keys = %w[author]
      expect(described_class.new(config).sanitize_text("author: Ana")).to eq("author: Ana")
    end
  end

  describe "#sanitize_text" do
    def leaks?(text, secret)
      sanitizer.sanitize_text(text).include?(secret)
    end

    it "tapa CLAVE=VALOR, CLAVE: VALOR y CLAVE => VALOR" do
      expect(sanitizer.sanitize_text("LOG_LEVEL=info DB_PASSWORD=abc x=1")).to eq("LOG_LEVEL=info DB_PASSWORD=[FILTERED] x=1")
      # Al principio del string es una asignación entera (un elemento de Env): se tapa hasta el final.
      expect(sanitizer.sanitize_text("DB_PASSWORD=abc LOG_LEVEL=info")).to eq("DB_PASSWORD=[FILTERED]")
      expect(sanitizer.sanitize_text("a.b-token: zz other=1")).to eq("a.b-token: [FILTERED] other=1")
      expect(sanitizer.sanitize_text("api_key => qq y")).to eq("api_key => [FILTERED] y")
    end

    it "tapa el valor sensible hasta el espacio, aunque se lleve el resto de una query o una coma" do
      expect(sanitizer.sanitize_text("a=1&token=SECRET&b=2 c=3")).to eq("a=1&token=[FILTERED] c=3")
      expect(sanitizer.sanitize_text("token: zz, other=1")).to eq("token: [FILTERED] other=1")
    end

    it "tapa la query de una URL con esquema y de un host:puerto" do
      expect(leaks?("GET https://api.x/cb?token=SECRET1", "SECRET1")).to be(false)
      expect(leaks?("redis://localhost:6379/0?password=SECRET2", "SECRET2")).to be(false)
    end

    it "tapa un par sensible dentro del valor entre comillas de otro" do
      expect(sanitizer.sanitize_text('msg="a token=z" n=1')).to eq('msg="a token=[FILTERED]" n=1')
    end

    it "tapa una clave que empieza con un dígito" do
      expect(sanitizer.sanitize_text("1token=x")).to eq("1token=[FILTERED]")
    end

    it "tapa las credenciales de Authorization escritas como texto" do
      expect(sanitizer.sanitize_text("Authorization: Bearer abc.def-ghi")).to eq("Authorization: [FILTERED]")
      expect(sanitizer.sanitize_text("Basic dXNlcjpwYXNz")).to eq("Basic [FILTERED]")
    end

    it "tapa la clave de una URL esquema://usuario:clave@host" do
      expect(sanitizer.sanitize_text("postgres://app:S3cr3t@db:5432/x")).to eq("postgres://app:[FILTERED]@db:5432/x")
      expect(sanitizer.sanitize_text("redis://:pw@h:1/0")).to eq("redis://:[FILTERED]@h:1/0")
    end

    it "tapa entera una clave de URL con una @ sin codificar" do
      expect(sanitizer.sanitize_text("postgres://app:p@ss@db/x")).to eq("postgres://app:[FILTERED]@db/x")
    end

    it "tapa el inspect de un Hash de Ruby 3.4 con claves Symbol" do
      expect(sanitizer.sanitize_text('{password: "SECRET"}')).to eq("{password: [FILTERED]}")
    end

    it "tapa una clave entre comillas (Hash#inspect) o entre corchetes (query)" do
      inspected = { "user" => { "password" => "S3cr3t" } }.inspect

      expect(sanitizer.sanitize_text("params=#{inspected}")).to eq('params={"user" => {"password" => [FILTERED]}}')
      expect(sanitizer.sanitize_text("POST /login?user[password]=S3cr3t&x=1 HTTP/1.1"))
        .to eq("POST /login?user[password]=[FILTERED] HTTP/1.1")
      expect(sanitizer.sanitize_text("opts={'token' => 'abc'}")).to eq("opts={'token' => [FILTERED]}")
    end

    it "respeta unfiltered_keys también con la clave entre comillas (el password de PPPoE)" do
      config.unfiltered_keys = %w[password]

      expect(sanitizer.sanitize_text('params={"password" => "pppoe123"} token=t'))
        .to eq('params={"password" => "pppoe123"} token=[FILTERED]')
    end

    it "deja ver el password de PPPoE de una fila de radcheck (viaja como attribute/value)" do
      rad_check = { "username" => "cli1", "attribute" => "Cleartext-Password", "value" => "pppoe123" }

      expect(sanitizer.call(rad_check)).to eq(rad_check)
      expect(sanitizer.sanitize_text("rad_check=#{rad_check.inspect}")).to eq("rad_check=#{rad_check.inspect}")
    end

    it "no altera una línea normal de Rails" do
      line = "Completed 200 OK in 5ms (Views: 1.2ms | ActiveRecord: 0.5ms)"

      expect(sanitizer.sanitize_text(line)).to eq(line)
    end
  end

  describe "hallazgos del MVF de exis_ray#24" do
    it "no deja que una clave no sensible se coma la sensible que la sigue (F3)" do
      expect(sanitizer.sanitize_text("Auth failed: token: SECRET")).not_to include("SECRET")
      expect(sanitizer.sanitize_text("Error: password = SECRET")).not_to include("SECRET")
    end

    it "no se cae con miles de pares seguidos (F10)" do
      expect { sanitizer.sanitize_text("a=" * 20_000) }.not_to raise_error
    end

    it "tapa el valor sensible entero (F1)" do
      expect(sanitizer.sanitize_text("Authorization: Token abc123def")).not_to include("abc123def")
      expect(sanitizer.sanitize_text("password=ab,cd;ef")).to eq("password=[FILTERED]")
      expect(sanitizer.sanitize_text('auth => {"user" => "SECRET"} next=1')).to eq("auth => [FILTERED] next=1")
    end

    it "tapa hasta el final un string que es entero una asignación sensible (un elemento de Env)" do
      env = ["SSL_SECRET=-----BEGIN PRIVATE KEY-----\nMIIEv\n-----END PRIVATE KEY-----", "API_TOKEN=abc def",
             "RAILS_LOG_LEVEL=info"]

      expect(sanitizer.call({ "Env" => env }))
        .to eq({ "Env" => ["SSL_SECRET=[FILTERED]", "API_TOKEN=[FILTERED]", "RAILS_LOG_LEVEL=info"] })
    end

    it "no tapa de más un texto que no arranca con una asignación sensible" do
      expect(sanitizer.sanitize_text("login ok token=abc user=ana")).to eq("login ok token=[FILTERED] user=ana")
    end

    it "tapa en el default lo que tapaban bug_bunny y docker-swarm (unión de sus listas)" do
      keys = %w[X-Api-Key api-key credential credentials private_key private-key csrf session_id session-id]

      keys.each do |key|
        expect(sanitizer.sensitive?(key)).to be(true), key
        expect(sanitizer.sanitize_text("#{key}: v1 n=1")).to eq("#{key}: [FILTERED] n=1"), key
      end
    end

    it "tapa un Symbol como un string (F2)" do
      expect(sanitizer.call({ note: :"password=SECRET" }).to_s).not_to include("SECRET")
    end

    it "tapa y recorta un string que no es UTF-8 (F8)" do
      latin = ("\xE9" * 600).dup.force_encoding("ISO-8859-1")

      result = sanitizer.call({ c: latin, b: ("\xFF" * 600).b })

      expect(result[:c]).to be_valid_encoding
      expect(result[:c]).to end_with("…[TRUNCATED size=600]")
      expect(result[:b]).to be_valid_encoding
    end

    it "recorta por el principio un diagnóstico de más de max_traverse_bytes, sin reemplazarlo (F12)" do
      result = sanitizer.call({ "exception.stacktrace" => "app/x.rb:1 token=S #{"x" * 70_000}" })

      expect(result["exception.stacktrace"]).to start_with("app/x.rb:1 token=[FILTERED]")
    end

    it "es la misma regla para una clave de Hash que para una clave en texto" do
      config.filtered_keys = %w[data]
      config.unfiltered_keys = %w[author]
      keys = %w[data DATA metadata author author_token password Cleartext-Password value x_api_key auth.user 1token]

      keys.each do |key|
        masked = !described_class.new(config).sanitize_text("#{key}=v1").include?("v1")
        expect(masked).to eq(described_class.new(config).sensitive?(key)), key
      end
    end
  end

  describe "#call: recorrido y límites" do
    it "no recorta el mensaje entero (un String en la raíz)" do
      expect(sanitizer.call("x" * 600)).to eq("x" * 600)
    end

    it "no recorta error_message (la clave legacy de exception.message)" do
      expect(sanitizer.call({ "error_message" => "x" * 600 })).to eq({ "error_message" => "x" * 600 })
    end

    it "recorta un valor string a max_value_chars" do
      expect(sanitizer.call({ comment: "x" * 600 })).to eq({ comment: "#{"x" * 500}…[TRUNCATED size=600]" })
    end

    it "no recorre una clave sensible con un Hash adentro" do
      expect(sanitizer.call({ auth: { user: "u", provider: "p" } })).to eq({ auth: "[FILTERED]" })
    end

    it "tapa el JSON embebido en un string y lo devuelve como string" do
      result = sanitizer.call({ payload: '{"password":"SECRET","n":1}' })

      expect(result).to eq({ payload: '{"password":"[FILTERED]","n":1}' })
    end

    it "recorre ActionController::Parameters y Struct" do
      params = ActionController::Parameters.new(user: { password: "S" })
      creds = Struct.new(:token).new("S")

      expect(sanitizer.call({ params: params, creds: creds }))
        .to eq({ params: { "user" => { "password" => "[FILTERED]" } }, creds: { token: "[FILTERED]" } })
    end

    it "reemplaza entero un valor de más de max_traverse_bytes, sin recorrerlo" do
      expect(sanitizer.call({ comment: "a" * 65_537 })).to eq({ comment: "[TOO_LARGE size=65537]" })
      expect(sanitizer.call({ body: "a" * 65_536 })).to eq({ body: "a" * 65_536 })
    end

    it "al mensaje entero de más de max_traverse_bytes lo recorta por el principio" do
      expect(sanitizer.call("a" * 65_537)).to eq("#{"a" * 65_536}…[TRUNCATED size=65537]")
    end

    it "recorta un array a max_array_items" do
      expect(sanitizer.call({ ids: (1..101).to_a })).to eq({ ids: (1..100).to_a + ["[TRUNCATED count=101]"] })
      expect(sanitizer.call({ ids: (1..100).to_a })).to eq({ ids: (1..100).to_a })
    end

    it "corta lo que pasa de MAX_DEPTH sin escribirlo" do
      deep = (1..25).reduce({ password: "S" }) { |acc, i| { "l#{i}": acc } }

      json = sanitizer.call(deep).to_json
      expect(json).to include("[TRUNCATED depth]")
      expect(json).not_to include('"S"')
    end

    it "corta lo que pasa de MAX_NODES" do
      result = sanitizer.call({ items: Array.new(100) { Array.new(101, 1) } }.merge(more: Array.new(100) { [1] }))

      expect(result.to_json).to include("[TRUNCATED nodes]")
    end

    it "no muta la entrada" do
      input = { password: "S", n: [1] }.freeze

      expect { sanitizer.call(input) }.not_to raise_error
      expect(input).to eq({ password: "S", n: [1] })
    end
  end
end
