require "./spec_helper"
require "http/server"

# What an app with azu's development dashboard answers, and what it was asked.
private class StubApp
  getter requests = [] of {String, String, String?}
  getter port : Int32
  property answers = {} of String => {Int32, String, String}

  def initialize
    @server = HTTP::Server.new do |context|
      request = context.request
      @requests << {"#{request.method} #{request.resource}", request.headers["Authorization"]? || request.headers["X-Requested-With"]? || "", request.body.try(&.gets_to_end)}
      status, type, body = @answers[request.path]? || {404, "text/plain", "nothing here"}
      context.response.status_code = status
      context.response.content_type = type
      context.response.headers["Set-Cookie"] = "session=private"
      context.response.print(body)
      if type == "text/event-stream"
        begin
          while true
            context.response.print("data: #{"x" * 1000}\n\n")
            context.response.flush
          end
        rescue IO::Error
        end
      end
    end
    @port = @server.bind_tcp("127.0.0.1", 0).port
    spawn { @server.listen }
    Fiber.yield
  end

  def close
    @server.close unless @server.closed?
  end
end

private def json_answer(value, status = 200)
  {status, "application/json", value.to_json}
end

private def dev_app(settings = "", trusted = true, environment = "development", &)
  stub = StubApp.new
  fixture do |config, root|
    file = File.join(root, "config.yml")
    File.write(file, <<-YAML)
      state_dir: #{config.state_dir}
      workspaces:
        app:
          root: #{config.workspace("app").root}
          trusted: #{trusted}
          environment: #{environment}
          app: {url: "http://127.0.0.1:#{stub.port}"#{settings}}
      YAML
    configured = AzuMCP::Config.load(file)
    yield AzuMCP::DevApp.new(configured, AzuMCP::TelemetryBroker.new(configured)), stub, configured.workspace("app").canonical
  end
ensure
  stub.try(&.close)
end

private def load_app(app : String) : Nil
  fixture do |config, root|
    file = File.join(root, "config.yml")
    File.write(file, "state_dir: #{config.state_dir}\nworkspaces:\n  app:\n    root: #{config.workspace("app").root}\n    app: #{app}\n")
    AzuMCP::Config.load(file)
  end
end

private def ids_of(found : JSON::Any) : Array(String)
  found["traces"].as_a.map(&.["id"].as_s)
end

private TRACES = [
  {id: "3", kind: "request", at: "2026-01-01T00:00:03Z", method: "GET", path: "/users", endpoint: "Shop::Users::IndexEndpoint", request_id: "r3", status: 200, duration: 12.5, error: nil, operations: 2, repeated: true, totals: [] of String},
  {id: "2", kind: "job", at: "2026-01-01T00:00:02Z", method: "JOB", path: "mail", endpoint: "DigestJob", request_id: "r1", status: nil, duration: 900.0, error: "KeyError", operations: 0, repeated: false, totals: [] of String},
  {id: "1", kind: "request", at: "2026-01-01T00:00:01Z", method: "POST", path: "/posts", endpoint: "Shop::Posts::CreateEndpoint", request_id: "r1", status: 404, duration: 3.0, error: nil, operations: 0, repeated: false, totals: [] of String},
]

describe AzuMCP::App do
  it "takes a loopback address only, and no key it does not know" do
    load_app(%({url: "http://localhost:4000", dashboard: /dev/dash, call: true, writes: true, headers: {Authorization: Bearer x}}))
    load_app(%({url: "http://[::1]:4000"}))
    ["https://127.0.0.1:4000", "http://example.com:4000", "http://127.0.0.1.example.com", "http://user:pass@127.0.0.1:4000",
     "http://127.0.0.1:4000/path", "http://0.0.0.0:4000", "http://169.254.169.254", "file:///etc/passwd"].each do |url|
      expect_raises(ArgumentError, /loopback/) { load_app(%({url: "#{url}"})) }
    end
    expect_raises(YAML::ParseException, /querry/) { load_app(%({url: "http://localhost:4000", querry: true})) }
    expect_raises(ArgumentError, /call: true/) { load_app(%({url: "http://localhost:4000", writes: true})) }
    expect_raises(ArgumentError, /dashboard/) { load_app(%({url: "http://localhost:4000", dashboard: "/a/../b"})) }
    %w(Host X-HTTP-Method-Override X-Requested-With X-Forwarded-For Content-Length).each do |name|
      expect_raises(ArgumentError, /cannot be set/) { load_app(%({url: "http://localhost:4000", headers: {#{name}: x}})) }
    end
    expect_raises(ArgumentError, /invalid value/) { load_app(%({url: "http://localhost:4000", headers: {Accept: "a\\r\\nX: b"}})) }
  end
end

describe AzuMCP::DevApp do
  it "lists traces by route, status, duration and request" do
    dev_app do |app, stub|
      stub.answers["/dev-dashboard/traces.json"] = json_answer({v: 1, enabled: true, traces: TRACES})

      all = app.traces("app", nil, nil, 0, nil, 20)
      ids_of(all).should eq(%w(3 2 1))
      all["traces"][0]["duration_ms"].as_f.should eq(12.5)
      ids_of(app.traces("app", "users::", nil, 0, nil, 20)).should eq(%w(3))
      ids_of(app.traces("app", nil, "4xx", 0, nil, 20)).should eq(%w(1))
      ids_of(app.traces("app", nil, "200", 0, nil, 20)).should eq(%w(3))
      ids_of(app.traces("app", nil, "failed", 0, nil, 20)).should eq(%w(2))
      ids_of(app.traces("app", nil, nil, 10, nil, 20)).should eq(%w(3 2))
      ids_of(app.traces("app", nil, nil, 0, "r1", 20)).should eq(%w(2 1))
      limited = app.traces("app", nil, nil, 0, nil, 1)
      ids_of(limited).should eq(%w(3))
      limited["matched"].should eq(3)
      app.traces("app", "/nowhere", nil, 0, nil, 20)["status"].should eq("empty")
      expect_raises(ArgumentError, /status/) { app.traces("app", nil, "slow", 0, nil, 20) }

      stub.answers["/dev-dashboard/traces.json"] = json_answer({v: 1, enabled: false, traces: [] of String})
      app.traces("app", nil, nil, 0, nil, 20)["status"].should eq("disabled")
    end
  end

  it "shows a trace without a bound value, a cache key, an address or a payload" do
    dev_app do |app, stub, app_root|
      stub.answers["/dev-dashboard/traces/3.json"] = json_answer(TRACES[0].merge({dropped: 1, payload: {headers: {Cookie: "PLANTED"}}, spans: [
        {source: "sql", name: "SELECT users", start: 1.00049, duration: 2.0, detail: "SELECT * FROM users WHERE name = 'PLANTED'\nPLANTED", statement: "SELECT * FROM users WHERE name = ? AND note = $$PLANTED$$",
         caller: File.join(app_root, "src/users.cr:7"), error: "duplicate key 'PLANTED'", depth: 0, repeated: true},
        {source: "cache", name: "get session:PLANTED", start: 3.0, duration: 0.1, detail: "memory, hit", depth: 0, repeated: false},
        {source: "http", name: "GET hooks.example.com/services/PLANTED", start: 4.0, duration: 5.0, detail: "answered 200", depth: 0, repeated: false},
        {source: "transaction", name: "commit", start: 5.0, duration: 5.0, detail: "PLANTED", depth: 0, repeated: false},
      ]}))
      found = app.trace("app", "3")
      found.to_json.should_not contain("PLANTED")
      sql, cache, http = found["spans"].as_a
      sql["statement"].as_s.should start_with("SELECT * FROM users WHERE name = ?")
      sql["caller"].should eq("src/users.cr:7")
      sql["start_ms"].should eq(1.0)
      sql["duration_ms"].should eq(2.0)
      cache["name"].should eq("get")
      cache["detail"].should eq("memory, hit")
      http["name"].should eq("GET hooks.example.com")
      found["trace"]["dropped"].should eq(1)

      stub.answers["/dev-dashboard/traces/9.json"] = json_answer({error: "This trace is no longer kept"}, 404)
      expect_raises(ArgumentError, /no longer kept/) { app.trace("app", "9") }
      expect_raises(ArgumentError, /number/) { app.trace("app", "../sql") }
    end
  end

  it "reads the catalog by section and by name" do
    dev_app do |app, stub|
      route = {service: "Users", method: "GET", path: "/users", handler: "Shop::Users::IndexEndpoint", summary: nil, access: "public",
               fields: [{name: "password", type: "string", required: true}], response: "User", tool: nil, request_schema: {type: "object"}, response_schema: nil}
      stub.answers["/dev-dashboard/catalog.json"] = json_answer({v: 1, endpoints: [route, route.merge({path: "/posts", handler: "Shop::Posts::IndexEndpoint"})], channels: [] of String,
                                                                 tables: [{name: "users", columns: [] of String}], sections: {jobs: [{name: "DigestJob"}]}, schemas: {} of String => String})
      all = app.catalog("app", nil, nil)["catalog"]
      all.as_h.keys.should eq(%w(endpoints channels tables jobs))
      all["endpoints"][0]["fields"][0]["name"].should eq("password")
      all["endpoints"][0]["request_schema"]?.should be_nil
      app.catalog("app", "jobs", nil)["catalog"].as_h.keys.should eq(%w(jobs))
      app.catalog("app", nil, "POSTS")["catalog"]["endpoints"].as_a.size.should eq(1)
      expect_raises(ArgumentError, /endpoints, channels, tables, jobs/) { app.catalog("app", "nope", nil) }
    end
  end

  it "says what is missing when the app cannot be asked" do
    dev_app do |app, stub|
      app.catalog("app", nil, nil)["status"].should eq("unavailable")
      app.catalog("app", nil, nil)["reason"].as_s.should contain("DevDashboard")
      stub.answers["/dev-dashboard/catalog.json"] = json_answer({error: "Open the dashboard at localhost"}, 403)
      app.catalog("app", nil, nil)["reason"].as_s.should contain("Open the dashboard")
      stub.close
      app.traces("app", nil, nil, 0, nil, 20)["reason"].as_s.should contain("azu dev")
    end
    dev_app(environment: "production", settings: ", query: true, call: true") do |app, stub|
      app.catalog("app", nil, nil)["status"].should eq("unavailable")
      expect_raises(ArgumentError, /development workspaces/) { app.data_query("app", "SELECT 1", "run", 5) }
      expect_raises(ArgumentError, /development workspaces/) { app.call("app", "GET", "/", nil, "application/json") }
      stub.requests.should be_empty
    end
    fixture do |config, _|
      app = AzuMCP::DevApp.new(config, AzuMCP::TelemetryBroker.new(config))
      app.catalog("app", nil, nil)["reason"].as_s.should contain("url")
      expect_raises(ArgumentError, /azu_data_query is off/) { app.data_query("app", "SELECT 1", "run", 5) }
      app.capabilities("app").should eq({app: "unavailable", data_query: false, endpoint_call: "off"})
    end
  end

  it "sends nothing for a tool that is off, or for a workspace that is not trusted" do
    dev_app do |app, stub|
      expect_raises(ArgumentError, /azu_data_query is off.*`query: true`/) { app.data_query("app", "SELECT 1", "run", 5) }
      expect_raises(ArgumentError, /azu_endpoint_call is off.*`call: true`/) { app.call("app", "GET", "/", nil, "application/json") }
      stub.requests.should be_empty
    end
    dev_app(settings: ", query: true, call: true", trusted: false) do |app, stub|
      expect_raises(ArgumentError, /not trusted/) { app.data_query("app", "SELECT 1", "run", 5) }
      expect_raises(ArgumentError, /not trusted/) { app.call("app", "GET", "/", nil, "application/json") }
      stub.requests.should be_empty
    end
  end

  it "reads rows without the columns that look like secrets" do
    dev_app(settings: ", query: true") do |app, stub|
      answer = {columns: %w(id password_digest), rows: [["1", "PLANTED"], ["2", nil], ["3", "PLANTED"]], duration_ms: 0.4, truncated: false}
      stub.answers["/dev-dashboard/sql"] = json_answer(answer.merge({secrets: %w(password_digest)}))
      found = app.data_query("app", "SELECT * FROM users", "run", 2)
      found["rows"].should eq(AzuMCP.json([["1", "[hidden]"], ["2", nil]]))
      found["truncated"].should eq(true)
      line, marker, body = stub.requests.last
      {line, marker}.should eq({"POST /dev-dashboard/sql", "azu-dashboard"})
      JSON.parse(body.to_s).should eq(AzuMCP.json({sql: "SELECT * FROM users", mode: "run"}))

      stub.answers["/dev-dashboard/sql"] = json_answer(answer)
      expect_raises(ArgumentError, /1\.32\.0/) { app.data_query("app", "SELECT * FROM users", "run", 2) }
      stub.answers["/dev-dashboard/sql"] = json_answer({error: "no such table: usrs", line: 1, column: 15, suggestion: "users"}, 422)
      expect_raises(ArgumentError, "no such table: usrs (line 1, column 15); did you mean users?") { app.data_query("app", "SELECT * FROM usrs", "run", 2) }
      stub.answers["/dev-dashboard/sql"] = json_answer({valid: false, problem: {error: "no such table: usrs"}})
      app.data_query("app", "SELECT * FROM usrs", "validate", 2)["problem"].should eq("no such table: usrs")
      expect_raises(ArgumentError, /mode/) { app.data_query("app", "SELECT 1", "write", 2) }
    end
  end

  it "calls the app with GET and HEAD, and with other methods only when they are allowed" do
    dev_app(settings: ", call: true, headers: {Authorization: Bearer dev-only}") do |app, stub|
      stub.answers["/posts"] = {200, "text/html", "<h1>Posts</h1>"}
      found = app.call("app", "get", "/posts?page=2", nil, "application/json")
      found["http_status"].should eq(200)
      found["content"].should eq("<h1>Posts</h1>")
      found["request_id"].as_s.should start_with("mcp-")
      found.to_json.should_not contain("private")
      found.to_json.should_not contain("dev-only")
      stub.requests.last[0..1].should eq({"GET /posts?page=2", "Bearer dev-only"})
      app.call("app", "HEAD", "/posts", nil, "application/json")["content"].should eq("")
      sent = stub.requests.size
      %w(POST PUT PATCH DELETE).each do |method|
        expect_raises(ArgumentError, /writes: true/) { app.call("app", method, "/posts", "{}", "application/json") }
      end
      expect_raises(ArgumentError, /method/) { app.call("app", "CONNECT", "/posts", nil, "application/json") }
      expect_raises(ArgumentError, /no body/) { app.call("app", "GET", "/posts", "{}", "application/json") }
      stub.requests.size.should eq(sent)
    end
    dev_app(settings: ", call: true, writes: true") do |app, stub|
      stub.answers["/posts"] = json_answer({id: 1}, 201)
      app.call("app", "POST", "/posts", %({"title":"x"}), "application/json")["http_status"].should eq(201)
      stub.requests.last.should eq({"POST /posts", "", %({"title":"x"})})
    end
  end

  it "never calls the dashboard, however the path is written, nor sends a second line" do
    dev_app(settings: ", call: true, writes: true") do |app, stub|
      %w(/dev-dashboard /dev-dashboard?clear=true /dev-dashboard/sql /%64ev-dashboard/sql /x/../dev-dashboard/sql //dev-dashboard/cql /Dev-Dashboard/ /./dev-dashboard).each do |path|
        expect_raises(ArgumentError, /not an endpoint/) { app.call("app", "POST", path, "{}", "application/json") }
      end
      ["posts", "http://example.com/", "/a b", "/a\r\nHost: evil", "/a#b", "/é"].each do |path|
        expect_raises(ArgumentError, /path starts/) { app.call("app", "GET", path, nil, "application/json") }
      end
      expect_raises(ArgumentError, /content type/) { app.call("app", "POST", "/a", "{}", "text/plain\r\nX: y") }
      stub.requests.should be_empty
      app.call("app", "GET", "/dev-dashboards", nil, "application/json")["http_status"].should eq(404)
    end
  end

  it "cuts off an answer that does not end, and leaves out one that is not text" do
    dev_app(settings: ", call: true") do |app, stub|
      stub.answers["/events"] = {200, "text/event-stream", ""}
      found = app.call("app", "GET", "/events", nil, "application/json")
      found["truncated"].should eq(true)
      found["content"].as_s.bytesize.should eq(AzuMCP::Loopback::MAX_ANSWER)
      stub.answers["/logo"] = {200, "image/png", "PNG"}
      logo = app.call("app", "GET", "/logo", nil, "application/json")
      logo["content"].raw.should be_nil
      logo["omitted"].should eq("a body of type image/png")
    end
  end

  # Closed with the request unread is a reset, closed after reading it an end without an answer.
  {"reset" => false, "closed" => true}.each do |ending, read_first|
    it "sends a request once when the connection is #{ending} without an answer" do
      server = TCPServer.new("127.0.0.1", 0)
      accepted = 0
      spawn do
        while client = server.accept?
          accepted += 1
          read_first ? HTTP::Request.from_io(client).as?(HTTP::Request).try(&.body.try(&.gets_to_end)) : client.read_byte
          client.close
        end
      end
      fixture do |config, root|
        file = File.join(root, "config.yml")
        File.write(file, "state_dir: #{config.state_dir}\nworkspaces:\n  app: {root: #{config.workspace("app").root}, trusted: true, app: {url: 'http://127.0.0.1:#{server.local_address.port}', call: true, writes: true}}\n")
        configured = AzuMCP::Config.load(file)
        expect_raises(ArgumentError, /broke off.*look before you repeat it/) do
          AzuMCP::DevApp.new(configured, AzuMCP::TelemetryBroker.new(configured)).call("app", "POST", "/posts", "{}", "application/json")
        end
      end
      accepted.should eq(1)
      server.close
    end
  end
end
