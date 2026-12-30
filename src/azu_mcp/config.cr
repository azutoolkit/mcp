require "yaml"
require "json"
require "digest/sha256"
require "file_utils"
require "random/secure"

module AzuMCP
  VERSION      = "0.1.0"
  REPOSITORIES = %w(azu azu_cli cql joobq joobq-pro authly session schema)
  MAX_FILE     = 1_048_576

  def self.json(value) : JSON::Any
    JSON.parse(value.to_json)
  end

  # Where the development app of a workspace answers, and which of the tools that act on it are on. An unknown key is an
  # error: a misspelt one must not look like a setting.
  class App
    include YAML::Serializable
    include YAML::Serializable::Strict
    getter url : String
    # Where the app mounts Azu::Handler::DevDashboard.
    getter dashboard : String = "/dev-dashboard"
    # azu_data_query may read rows.
    getter query : Bool = false
    # azu_endpoint_call may send GET and HEAD; with `writes`, the other methods too.
    getter call : Bool = false
    getter writes : Bool = false
    # Sent with each azu_endpoint_call, such as a development token: a model never sees them.
    getter headers : Hash(String, String) = {} of String => String

    # What decides where a request goes, whom it seems to come from or what it is.
    RESERVED = /\A(?:host|connection|content-.*|transfer-encoding|upgrade|te|trailer|expect|x-http-method-override|x-forwarded-.*|forwarded|x-requested-with|x-request-id)\z/i

    # Reads it as an App rather than as an `App?`, whose error would not name the wrong key.
    module Reader
      def self.from_yaml(context : YAML::ParseContext, node : YAML::Nodes::Node) : App
        App.new(context, node)
      end
    end

    def uri : URI
      URI.parse(url)
    end

    def host : String
      uri.hostname || ""
    end

    def port : Int32
      uri.port || 80
    end

    def authority : String
      "#{uri.host}:#{port}"
    end

    def validate! : Nil
      plain = uri.path.in?("", "/") && !uri.user && !uri.query && !uri.fragment
      loopback = host == "localhost" || host == "::1" || host.matches?(/\A127(?:\.\d{1,3}){3}\z/)
      raise ArgumentError.new("The app's url is http://, a loopback host and a port") unless uri.scheme == "http" && loopback && plain
      raise ArgumentError.new("The app's dashboard is a path such as /dev-dashboard") unless dashboard.matches?(/\A(?:\/[\w-]+)+\z/)
      raise ArgumentError.new("The app's writes need call: true") if writes && !call
      headers.each do |name, value|
        raise ArgumentError.new("The app's header #{name.inspect} cannot be set") if name.matches?(RESERVED) || !name.matches?(/\A[A-Za-z0-9-]+\z/)
        raise ArgumentError.new("The app's header #{name} has an invalid value") unless value.matches?(/\A[ -~]*\z/)
      end
    end
  end

  class Workspace
    include YAML::Serializable
    getter root : String
    getter trusted : Bool = false
    getter environment : String = "development"
    getter repositories : Hash(String, String) = {} of String => String
    getter snapshot : String? = nil
    @[YAML::Field(converter: AzuMCP::App::Reader)]
    getter app : App? = nil
    getter crystalline : String? = nil
    getter azu : String = "azu"
    getter crystal : String = "crystal"

    def initialize(@root, @trusted = false)
    end

    def canonical : String
      File.realpath(root)
    end

    def trust! : Nil
      raise ArgumentError.new("Workspace is not trusted; enable trusted in the user-owned MCP configuration") unless trusted
    end
  end

  class Target
    include YAML::Serializable
    getter host : String
    getter config : String
    getter workspace : String
    getter enabled : Bool = false
    getter runner : String = "azu-mcp"

    def validate! : Nil
      raise ArgumentError.new("Target is disabled") unless enabled
      raise ArgumentError.new("Invalid SSH host") unless host.matches?(/\A[A-Za-z0-9_][A-Za-z0-9_.@-]*\z/)
      raise ArgumentError.new("Invalid runner path") unless runner.matches?(/\A[A-Za-z0-9_\/.:-]+\z/)
      raise ArgumentError.new("Remote config must be an absolute safe path") unless config.matches?(/\A\/[A-Za-z0-9_\/.:-]+\z/) && !config.split('/').includes?("..")
    end
  end

  class Config
    include YAML::Serializable
    getter workspaces : Hash(String, Workspace) = {} of String => Workspace
    getter targets : Hash(String, Target) = {} of String => Target
    getter state_dir : String = File.join(ENV["XDG_STATE_HOME"]? || File.join(Path.home.to_s, ".local/state"), "azu-mcp")
    getter production_enabled : Bool = false

    def initialize(@workspaces, @state_dir)
    end

    def self.load(path : String) : Config
      raise ArgumentError.new("Configuration exceeds 64 KiB") if File.size(path) > 65_536
      config = from_yaml(File.read(path))
      raise ArgumentError.new("Configure at least one workspace") if config.workspaces.empty?
      config.workspaces.each do |name, workspace|
        raise ArgumentError.new("Invalid workspace id") unless name.matches?(/\A[\w-]{1,64}\z/)
        raise ArgumentError.new("Workspace root must be absolute") unless Path[workspace.root].absolute?
        workspace.canonical
        workspace.app.try(&.validate!)
        workspace.repositories.each_key do |repo|
          raise ArgumentError.new("Unsupported repository: #{repo}") unless REPOSITORIES.includes?(repo)
        end
      end
      config
    end

    def workspace(id : String) : Workspace
      workspaces[id]? || raise ArgumentError.new("Unknown workspace")
    end

    def prepare : Nil
      Dir.mkdir_p(state_dir, 0o700)
      raise ArgumentError.new("State directory must not be a symlink") if File.symlink?(state_dir)
      File.chmod(state_dir, 0o700)
    end
  end

  module Paths
    def self.safe(root : String, relative : String, exists = true) : String
      raise ArgumentError.new("Use a relative path") if Path[relative].absolute? || relative.split('/').includes?("..") || relative.includes?('\0')
      raise ArgumentError.new("Sensitive or generated path is excluded") if relative.split('/').any? { |part| part.starts_with?('.') || %w(node_modules bin tmp log vendor).includes?(part) } || relative.matches?(/(?:secret|credential|\.pem$|\.key$|\.db$|\.sqlite)/i)
      base = File.realpath(root)
      candidate = File.expand_path(relative, base)
      # Check all existing ancestors, including symlinks, even for new files.
      ancestor = candidate
      until File.exists?(ancestor) || File.symlink?(ancestor)
        ancestor = File.dirname(ancestor)
      end
      resolved = File.realpath(ancestor)
      raise ArgumentError.new("Path escapes configured root") unless resolved == base || resolved.starts_with?(base + "/")
      raise ArgumentError.new("File does not exist") if exists && !File.file?(candidate)
      candidate
    end

    def self.read(root : String, relative : String) : String
      path = safe(root, relative)
      raise ArgumentError.new("File exceeds 1 MiB") if File.size(path) > MAX_FILE
      File.read(path)
    end
  end

  module Redaction
    SENSITIVE = /password|passwd|secret|token|authorization|cookie|params|parameters|bindings|payload|email|body|preview/i

    def self.clean(value : JSON::Any, depth = 0) : JSON::Any
      return JSON::Any.new("[truncated]") if depth > 12
      case raw = value.raw
      when Hash
        filtered = {} of String => JSON::Any
        raw.first(100).each { |key, entry| filtered[key] = key.matches?(SENSITIVE) ? JSON::Any.new("[redacted]") : clean(entry, depth + 1) }
        JSON::Any.new(filtered)
      when Array
        JSON::Any.new(raw.first(200).map { |entry| clean(entry, depth + 1) })
      when String
        JSON::Any.new(text(raw)[0, 4096])
      else
        value
      end
    end

    def self.text(value : String) : String
      value.gsub(/([a-z]+:\/\/)[^\s\/@]+:[^\s\/@]+@/i, "\\1[redacted]@")
        .gsub(/((?:password|passwd|secret|token|authorization|api_key)["']?\s*[=:]\s*)(?:"[^"\n]*"|'[^'\n]*'|[^\s,;]+)/i, "\\1[redacted]")
        .gsub(/Bearer\s+[^\s]+/i, "Bearer [redacted]")
    end

    # Stored plans keep exact bytes for hash revalidation and local review.
    # Model-facing previews must not disclose generated .env credentials.
    def self.public_view(value : JSON::Any, depth = 0) : JSON::Any
      return JSON::Any.new("[truncated]") if depth > 32
      case raw = value.raw
      when Hash
        sensitive_file = raw["path"]?.try(&.as_s?).try { |path| path.matches?(/(?:^|\/)\.env|secret|credential|\.pem$|\.key$/i) }
        JSON::Any.new(raw.to_h do |key, child|
          {key, key.matches?(SENSITIVE) || (key == "content" && sensitive_file) ? JSON::Any.new("[redacted]") : public_view(child, depth + 1)}
        end)
      when Array
        JSON::Any.new(raw.map { |child| public_view(child, depth + 1) })
      when String
        JSON::Any.new(text(raw))
      else
        value
      end
    end
  end
end
