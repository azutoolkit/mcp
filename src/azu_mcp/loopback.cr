module AzuMCP
  record Reply, status : Int32, headers : HTTP::Headers, text : String, truncated : Bool, request_id : String

  # One HTTP request to an app on this machine, on a socket of its own: no redirect is followed, nothing is sent twice
  # (`HTTP::Client` repeats a request whose connection broke), and an answer that does not end is cut off.
  module Loopback
    DEADLINE   = 20.seconds
    MAX_ANSWER = 65_536
    MAX_OWN    = 8 * MAX_FILE
    CONNECT    = 3.seconds

    # *own* is a request to the dashboard, as its page would send it, and may bring more.
    def self.exchange(app : App, method : String, path : String, body : String?, own : Bool, content_type : String) : Reply
      deadline = Time.instant + DEADLINE
      request_id = "mcp-#{Random::Secure.hex(8)}"
      request = HTTP::Request.new(method, path, headers(app, body, own, content_type, request_id), body)
      socket = TCPSocket.new(app.host, app.port, connect_timeout: CONNECT)
      reply = nil
      begin
        socket.write_timeout = socket.read_timeout = DEADLINE
        request.to_io(socket)
        socket.flush
        HTTP::Client::Response.from_io?(socket, ignore_body: method == "HEAD") do |response|
          next unless response # closed without an answer
          text, truncated = read(response.body_io?, socket, deadline, own ? MAX_OWN : MAX_ANSWER)
          reply = Reply.new(response.status_code, response.headers, text, truncated, response.headers["X-Request-ID"]? || request_id)
        end
      ensure
        socket.close rescue nil
      end
      reply || raise IO::Error.new("The app closed the connection without an answer")
    end

    private def self.headers(app : App, body : String?, own : Bool, content_type : String, request_id : String) : HTTP::Headers
      headers = HTTP::Headers{"Host" => app.authority, "Connection" => "close", "User-Agent" => "azu-mcp/#{VERSION}",
                              "X-Request-ID" => request_id, "Accept" => "application/json, text/*;q=0.9, */*;q=0.1"}
      headers["Content-Type"] = content_type if body
      # The dashboard runs a statement only for its own script, which says so with this header.
      own ? (headers["X-Requested-With"] = "azu-dashboard") : app.headers.each { |name, value| headers[name] = value }
      headers
    end

    # What came until the answer ended, the limit or the deadline: an event stream never ends.
    private def self.read(body : IO?, socket : TCPSocket, deadline : Time::Instant, limit : Int32) : {String, Bool}
      return {"", false} unless body
      kept = IO::Memory.new
      buffer = Bytes.new(16_384)
      until kept.bytesize > limit
        left = deadline - Time.instant
        return {text(kept, limit), true} if left <= Time::Span.zero
        socket.read_timeout = left
        count = body.read(buffer)
        return {text(kept, limit), false} if count.zero?
        kept.write(buffer[0, count])
      end
      {text(kept, limit), true}
    rescue ex : IO::TimeoutError
      raise ex if kept.nil? || kept.empty?
      {text(kept, limit), true}
    end

    private def self.text(kept : IO::Memory, limit : Int32) : String
      String.new(kept.to_slice[0, Math.min(kept.bytesize, limit)]).scrub
    end
  end
end
