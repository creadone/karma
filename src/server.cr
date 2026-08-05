require "./server/client_session"

module Karma
  class Server
    @network_context : Fiber::ExecutionContext
    @command_context : Fiber::ExecutionContext?
    @server : TCPServer

    def initialize(
      @cluster : Cluster,
      network_context : Fiber::ExecutionContext? = nil,
      command_context : Fiber::ExecutionContext? = nil,
    )
      if network_context
        @network_context = network_context
        @command_context = command_context
      else
        if Karma::Wal.enabled?
          @network_context = Fiber::ExecutionContext.default
          @command_context = Fiber::ExecutionContext::Parallel.new("karma-data", Karma.config.workers)
        else
          data_context = Fiber::ExecutionContext::Parallel.new("karma-data", Karma.config.workers)
          @network_context = data_context
          @command_context = nil
        end
      end
      @server = build_listener
      @stopping = Atomic(Bool).new(false)
      @clients = [] of TCPSocket
      @clients_mutex = Sync::Mutex.new
    end

    def handle(client : TCPSocket)
      begin
        ClientSession.new(client, @cluster, @command_context).run
      ensure
        unregister(client)
        close_client(client)
      end
    end

    def start!
      return accept_loop if Fiber::ExecutionContext.current == @network_context

      result = Channel(Exception?).new(1)
      @network_context.spawn(name: "karma-accept") do
        begin
          accept_loop
          result.send(nil)
        rescue ex
          result.send(ex)
        end
      end

      if error = result.receive
        raise error
      end
    end

    private def accept_loop : Nil
      while client = @server.accept?
        if @stopping.get
          close_client(client)
          next
        end

        register(client)
        spawn_client(client)
      end
    rescue ex
      raise ex unless @stopping.get
    end

    def stop! : Nil
      @stopping.set(true)
      initial_clients = active_client_count
      Karma::Log.info("server.stop_begin", "active_clients=#{initial_clients}")

      close_listener
      if drain_clients(Karma.config.shutdown_timeout_seconds.seconds)
        Karma::Log.info("server.drain_complete", "active_clients=0")
        return
      end

      forced_clients = active_client_count
      Karma::Log.info("server.drain_timeout", "active_clients=#{forced_clients}")
      close_active_clients
      drain_clients(1.second)
      Karma::Log.info("server.force_close", "closed_clients=#{forced_clients} remaining_clients=#{active_client_count}")
    end

    private def close_listener : Nil
      return close_listener_in_context if Fiber::ExecutionContext.current == @network_context

      done = Channel(Nil).new(1)
      @network_context.spawn(name: "karma-close-listener") do
        close_listener_in_context
        done.send(nil)
      end
      done.receive
    end

    private def spawn_client(client : TCPSocket) : Nil
      @network_context.spawn(name: "karma-client") { handle(client) }
    end

    private def close_listener_in_context : Nil
      @server.close
    rescue IO::Error
    end

    private def register(client : TCPSocket) : Nil
      @clients_mutex.synchronize do
        @clients << client
      end
    end

    private def unregister(client : TCPSocket) : Nil
      @clients_mutex.synchronize do
        @clients.delete(client)
      end
    end

    private def active_clients : Array(TCPSocket)
      @clients_mutex.synchronize { @clients.dup }
    end

    private def active_client_count : Int32
      @clients_mutex.synchronize { @clients.size }
    end

    private def drain_clients(timeout : Time::Span) : Bool
      deadline = Time.instant + timeout
      until active_client_count == 0
        return false if timeout <= Time::Span.zero || Time.instant >= deadline

        sleep 10.milliseconds
      end

      true
    end

    private def close_active_clients : Nil
      clients = active_clients
      return clients.each { |client| close_client(client) } if Fiber::ExecutionContext.current == @network_context

      done = Channel(Nil).new(1)
      @network_context.spawn(name: "karma-close-clients") do
        clients.each { |client| close_client(client) }
        done.send(nil)
      end
      done.receive
    end

    private def close_client(client : TCPSocket) : Nil
      client.close
    rescue
    end

    private def build_listener : TCPServer
      result = Channel(TCPServer | Exception).new(1)
      @network_context.spawn(name: "karma-listener") do
        begin
          server = TCPServer.new(Karma.config.host, Karma.config.port)
          server.tcp_nodelay = Karma.config.tcp_nodelay
          result.send(server)
        rescue ex
          result.send(ex)
        end
      end

      case value = result.receive
      in TCPServer
        value
      in Exception
        raise value
      end
    end
  end
end
