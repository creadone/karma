module Karma
  class ClientSession(Client)
    def initialize(
      @client : Client,
      @cluster : Cluster,
      @command_context : Fiber::ExecutionContext? = nil,
    )
    end

    def run : Nil
      configure_timeouts

      while message = @client.gets('\n', Karma.config.max_request_bytes + 1, chomp: true)
        if message.bytesize > Karma.config.max_request_bytes
          write_line(Karma::Protocol.error("request_too_large", "Request exceeds #{Karma.config.max_request_bytes} bytes"))
          break
        end

        if answer = execute(message)
          write_line(answer)
        end
      end
    rescue IO::TimeoutError
      nil
    rescue IO::Error
      nil
    end

    private def configure_timeouts : Nil
      @client.read_timeout = Karma.config.read_timeout_seconds.seconds if Karma.config.read_timeout_seconds > 0
      @client.write_timeout = Karma.config.write_timeout_seconds.seconds if Karma.config.write_timeout_seconds > 0
    end

    private def execute(message : String) : String
      context = @command_context
      return Commands.call(message, @cluster) if context.nil? || direct_point_command?(message)

      result = Channel(String).new(1)
      context.spawn(name: "karma-command") do
        result.send(Commands.call(message, @cluster))
      end
      result.receive
    end

    private def direct_point_command?(message : String) : Bool
      message.includes?(%q("op":"counter.increment")) ||
        message.includes?(%q("op":"series.increment")) ||
        message.includes?(%q("op":"counter.sum")) ||
        message.includes?(%q("op":"series.sum"))
    end

    private def write_line(message : String) : Nil
      @client << message << "\n"
      @client.flush
    end
  end
end
