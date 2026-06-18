require "file_utils"
require "json"
require "option_parser"
require "socket"

require "../src/karma"

host = "127.0.0.1"
port = 19_091
clients = 4
keys = 10_000
single_rounds = 100_000
series = "api_requests"
bucket = 20260618_u64
wal_fsync = false
wal_batch_size = 1_024
wal_batch_wait_microseconds = 0
dump_dir = File.join(Dir.tempdir, "karma_fast_increment_profile_#{Process.pid}")

def bool_flag(value : String) : Bool
  case value
  when "true"
    true
  when "false"
    false
  else
    raise "Expected true or false, got #{value}"
  end
end

OptionParser.parse do |parser|
  parser.banner = "Usage: crystal build --release -D karma_profile_fast_increment scripts/fast_increment_profile.cr -o bin/karma_fast_increment_profile"

  parser.on("--host=host", "Host to bind/connect (default: #{host})") { |value| host = value }
  parser.on("--port=port", "Port to bind/connect (default: #{port})") { |value| port = value.to_i }
  parser.on("--clients=count", "Concurrent TCP clients (default: #{clients})") { |value| clients = value.to_i }
  parser.on("--keys=count", "Number of distinct keys (default: #{keys})") { |value| keys = value.to_i }
  parser.on("--single-rounds=count", "Single increment rounds (default: #{single_rounds})") { |value| single_rounds = value.to_i }
  parser.on("--series=name", "Series name (default: #{series})") { |value| series = value }
  parser.on("--bucket=yyyymmdd", "Bucket date (default: #{bucket})") { |value| bucket = value.to_u64 }
  parser.on("--wal-fsync=flag", "Fsync WAL writes (default: #{wal_fsync})") { |value| wal_fsync = bool_flag(value) }
  parser.on("--wal-batch-size=count", "Maximum WAL entries flushed by one writer batch (default: #{wal_batch_size})") { |value| wal_batch_size = value.to_i }
  parser.on("--wal-batch-wait-us=microseconds", "Maximum WAL writer wait for additional entries (default: #{wal_batch_wait_microseconds})") { |value| wal_batch_wait_microseconds = value.to_i }
  parser.on("--dump-dir=path", "Data directory (default: temp dir)") { |value| dump_dir = value }
  parser.on("-h", "--help", "Show this help") do
    puts parser
    exit
  end
end

raise "Build with -D karma_profile_fast_increment" unless Karma::FastIncrementProfile.enabled?
raise "clients must be greater than 0" unless clients > 0
raise "keys must be greater than 0" unless keys > 0
raise "single-rounds must be greater than 0" unless single_rounds > 0
raise "wal-batch-size must be greater than 0" unless wal_batch_size > 0
raise "wal-batch-wait-us must be >= 0" unless wal_batch_wait_microseconds >= 0

Karma.configure do |config|
  config.host = host
  config.port = port
  config.dump_dir = dump_dir
  config.restore = false
  config.log = false
  config.wal = true
  config.wal_fsync = wal_fsync
  config.wal_batch_size = wal_batch_size
  config.wal_batch_wait_microseconds = wal_batch_wait_microseconds
  config.query_timeout_ms = 0
  config.max_request_bytes = 64 * 1024 * 1024
  config.max_response_bytes = 64 * 1024 * 1024
end

Dir.mkdir_p(dump_dir)
cluster = Karma::Cluster.new
server = Karma::Server.new(cluster)
spawn server.start!

def connect_with_retry(host : String, port : Int32) : TCPSocket
  last_error = nil
  100.times do
    begin
      return TCPSocket.new(host, port)
    rescue ex
      last_error = ex
      sleep 10.milliseconds
    end
  end

  raise last_error || "Cannot connect to #{host}:#{port}"
end

def request!(socket : TCPSocket, payload) : JSON::Any
  socket << payload.to_json << "\n"
  line = socket.gets || raise "Connection closed"
  parsed = JSON.parse(line)
  unless parsed["success"].as_bool
    raise "#{parsed["error_code"]}: #{parsed["response"]}"
  end
  parsed["response"]
end

def percentile(sorted : Array(Float64), percentile : Float64) : Float64
  return 0.0 if sorted.empty?

  index = ((sorted.size - 1) * percentile).round.to_i
  sorted[index]
end

def benchmark_increment(operations : Int32, clients : Int32, host : String, port : Int32, keys : Int32, series : String, bucket : UInt64)
  channel = Channel(NamedTuple(latencies: Array(Float64), error: String?)).new
  started = Time.monotonic

  clients.times do |client_index|
    spawn do
      latencies = [] of Float64
      socket = connect_with_retry(host, port)
      begin
        operations.times do |index|
          next unless index % clients == client_index

          key = (index % keys + 1).to_u64
          request_started = Time.monotonic
          request!(socket, {v: 2, op: "counter.increment", series: series, key: key, bucket: bucket, value: 1_u64})
          latencies << (Time.monotonic - request_started).total_milliseconds
        end
        channel.send({latencies: latencies, error: nil})
      rescue ex
        channel.send({latencies: latencies, error: ex.message || ex.class.name})
      ensure
        socket.close unless socket.closed?
      end
    end
  end

  all_latencies = [] of Float64
  errors = [] of String
  clients.times do
    result = channel.receive
    all_latencies.concat(result[:latencies])
    errors << result[:error].not_nil! unless result[:error].nil?
  end
  raise errors.join("; ") unless errors.empty?

  duration_ms = (Time.monotonic - started).total_milliseconds
  sorted = all_latencies.sort
  per_second = duration_ms > 0.0 ? operations.to_f / (duration_ms / 1000.0) : 0.0
  {
    name:           "tcp_single_increment",
    operations:     operations,
    requests:       all_latencies.size,
    duration_ms:    duration_ms,
    per_second:     per_second,
    latency_p50_ms: percentile(sorted, 0.50),
    latency_p95_ms: percentile(sorted, 0.95),
  }
end

Karma::FastIncrementProfile.reset
result = benchmark_increment(single_rounds, clients, host, port, keys, series, bucket)
profile = JSON.parse(Karma::FastIncrementProfile.to_json)

puts({
  host:                        host,
  port:                        port,
  clients:                     clients,
  keys:                        keys,
  single_rounds:               single_rounds,
  series:                      series,
  bucket:                      bucket,
  wal:                         true,
  wal_fsync:                   wal_fsync,
  wal_batch_size:              wal_batch_size,
  wal_batch_wait_microseconds: wal_batch_wait_microseconds,
  dump_dir:                    dump_dir,
  result:                      result,
  profile:                     profile,
}.to_json)

FileUtils.rm_rf(dump_dir)
