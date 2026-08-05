require "json"
require "./commands/directive"
require "./commands/point_command"
require "./commands/counter/*"
require "./commands/idempotency/*"
require "./commands/ingest/*"
require "./commands/snapshot/*"
require "./commands/system/*"
require "./commands/tree/*"
require "./commands/registry"
require "./commands/request_fields"
require "./commands/v2_parser"
require "./commands/parser"
require "./commands/validation_rules"
require "./commands/validator"

module Karma
  module Commands
    # A persisted point mutation waiting for state/WAL group commit.
    struct PointIncrementJob
      getter command : PointIncrement
      getter cluster : Cluster
      getter result : Channel(Exception?)

      def initialize(@command : PointIncrement, @cluster : Cluster, @result : Channel(Exception?))
      end
    end

    @@point_increment_channel : Channel(PointIncrementJob)?
    @@point_increment_start_mutex = Sync::Mutex.new

    def self.call(message, cluster, persist = true, authorize = true, synchronize = true, enforce_request_size = true, enforce_role = true)
      started_at = Time.instant
      protocol_version = Karma::Protocol::VERSION
      if enforce_request_size && request_too_large?(message)
        Karma::Operations.record_command(false, elapsed_ms(started_at))
        return Karma::Protocol.error("request_too_large", "Request exceeds #{Karma.config.max_request_bytes} bytes", protocol_version)
      end

      begin
        payload = JSON.parse(message)
        object = payload.as_h
        require_v2_request!(object)
        if fast_answer = fast_path(object, cluster, persist, authorize, synchronize, enforce_role)
          Karma::Operations.record_command(true, elapsed_ms(started_at))
          return fast_answer
        end

        directive = parse_object(message, object)

        if known?(directive)
          authenticate(directive) if authorize
          validate(directive)
          enforce_role!(directive) if enforce_role
          applied = apply(directive, cluster, persist, synchronize)
          idempotent = nil
          response = if applied.is_a?(Karma::Idempotency::Result)
                       idempotent = applied.idempotent
                       applied.value
                     else
                       applied
                     end
          answer = Karma::Protocol.success(response, protocol_version, idempotent: idempotent)
          if response_too_large?(answer)
            Karma::Operations.record_command(false, elapsed_ms(started_at))
            return Karma::Protocol.error("response_too_large", "Response exceeds #{Karma.config.max_response_bytes} bytes", protocol_version)
          end

          Karma::Operations.record_command(true, elapsed_ms(started_at))
          return answer
        else
          raise Karma::Error.new("unknown_command", "Unknown command #{directive.command}")
        end
      rescue e : JSON::ParseException
        Karma::Operations.record_command(false, elapsed_ms(started_at))
        return Karma::Protocol.error("invalid_json", e.message || "Invalid JSON", protocol_version)
      rescue e : KeyError | TypeCastError
        Karma::Operations.record_command(false, elapsed_ms(started_at))
        return Karma::Protocol.error("validation_error", e.message || "Invalid request", protocol_version)
      rescue e : Karma::Error
        Karma::Operations.record_command(false, elapsed_ms(started_at))
        return Karma::Protocol.error(e.code, e.message || e.code, protocol_version)
      rescue e
        Karma::Operations.record_command(false, elapsed_ms(started_at))
        return Karma::Protocol.error("internal_error", e.message || e.class.name, protocol_version)
      end
    end

    private def self.elapsed_ms(started_at : Time::Instant) : Float64
      started_at.elapsed.total_milliseconds
    end

    private def self.request_too_large?(message : String) : Bool
      max_request_bytes = Karma.config.max_request_bytes
      max_request_bytes > 0 && message.bytesize > max_request_bytes
    end

    private def self.response_too_large?(response : String) : Bool
      max_response_bytes = Karma.config.max_response_bytes
      max_response_bytes > 0 && response.bytesize > max_response_bytes
    end

    private def self.fast_path(object : Hash(String, JSON::Any), cluster, persist : Bool, authorize : Bool, synchronize : Bool, enforce_role : Bool) : String?
      return nil if authorize && (Karma.config.auth_token || Karma.config.read_auth_token)
      return nil if object.has_key?("token") || object.has_key?("idempotency_key") || object.has_key?("fingerprint") || object.has_key?("idempotency_created_at_unix")
      return nil if object.has_key?("range")

      command : PointCommand = case object["op"].as_s
      when "counter.sum", "series.sum"
        PointSum.new(tree_or_series(object), key_from(object))
      when "counter.increment", "series.increment"
        return nil if enforce_role && Karma.config.role == "slave"
        value = value_from(object) || 1_u64
        raise Karma::Error.new("validation_error", "Field value must be greater than 0") if value == 0_u64

        PointIncrement.new(
          tree_or_series(object),
          key_from(object),
          date_or_bucket(object) || Karma::TimeSeries::Bucket.today.value,
          value
        )
      else
        return nil
      end

      case command
      in PointSum
        result = if synchronize
                   Karma::State.synchronize_point(cluster, command.series, command.key) do
                     fast_tree_required(command.series, cluster).sum(command.key)
                   end
                 else
                   fast_tree_required(command.series, cluster).sum(command.key)
                 end
        Karma::Protocol.success_uint64(result)
      in PointIncrement
        if synchronize && persist && Karma::Wal.enabled?
          apply_fast_increment_batched(command, cluster)
        else
          apply_fast_increment(command, cluster, persist, synchronize)
        end
        Karma::Protocol.success_uint64(command.value)
      end
    end

    private def self.apply_fast_increment_batched(command : PointIncrement, cluster : Cluster) : UInt64
      result = Channel(Exception?).new(1)
      {% if flag?(:karma_profile_fast_increment) %}
        total_started = Time.instant
        send_started = total_started
      {% end %}
      point_increment_channel.send(PointIncrementJob.new(command, cluster, result))
      {% if flag?(:karma_profile_fast_increment) %}
        Karma::FastIncrementProfile.record_timer("fast_channel_send", Karma::FastIncrementProfile.elapsed_ns(send_started))
        result_started = Time.instant
      {% end %}
      error = result.receive
      {% if flag?(:karma_profile_fast_increment) %}
        Karma::FastIncrementProfile.record_timer("fast_result_wait", Karma::FastIncrementProfile.elapsed_ns(result_started))
        Karma::FastIncrementProfile.record_timer("fast_total_wait", Karma::FastIncrementProfile.elapsed_ns(total_started))
      {% end %}
      if error
        raise error
      end

      command.value
    end

    private def self.point_increment_channel : Channel(PointIncrementJob)
      @@point_increment_start_mutex.synchronize do
        if channel = @@point_increment_channel
          return channel
        end

        created = Channel(PointIncrementJob).new
        @@point_increment_channel = created
        Fiber::ExecutionContext.default.spawn(name: "karma-increment-batcher") do
          point_increment_worker_loop(created)
        end
        created
      end
    end

    private def self.point_increment_worker_loop(channel : Channel(PointIncrementJob)) : Nil
      loop do
        jobs = [channel.receive]
        {% if flag?(:karma_profile_fast_increment) %}
          drain_started = Time.instant
        {% end %}
        drain_point_increment_jobs(channel, jobs)
        {% if flag?(:karma_profile_fast_increment) %}
          Karma::FastIncrementProfile.record_timer("fast_worker_drain", Karma::FastIncrementProfile.elapsed_ns(drain_started))
          Karma::FastIncrementProfile.record_size("fast_worker_batch_jobs", jobs.size)
        {% end %}
        process_point_increment_jobs(jobs)
      end
    rescue ex
      Karma::Log.error("counter.increment_batcher_stopped", ex.message || ex.class.name)
    end

    private def self.drain_point_increment_jobs(channel : Channel(PointIncrementJob), jobs : Array(PointIncrementJob)) : Nil
      max = Karma.config.wal_batch_size
      max = 1 if max < 1

      Fiber.yield
      drain_available_point_increment_jobs(channel, jobs, max)
      return if jobs.size >= max

      wait_us = Karma.config.wal_batch_wait_microseconds
      return if wait_us <= 0

      deadline = Time.instant + wait_us.microseconds
      loop do
        break if jobs.size >= max
        remaining = deadline - Time.instant
        break if remaining <= Time::Span.zero

        select
        when job = channel.receive
          jobs << job
        when timeout(remaining)
          break
        end
      end
    end

    private def self.drain_available_point_increment_jobs(channel : Channel(PointIncrementJob), jobs : Array(PointIncrementJob), max : Int32) : Nil
      loop do
        break if jobs.size >= max

        select
        when job = channel.receive
          jobs << job
        when timeout(Time::Span.zero)
          break
        end
      end
    end

    private def self.process_point_increment_jobs(jobs : Array(PointIncrementJob)) : Nil
      index = 0
      while index < jobs.size
        cluster = jobs[index].cluster
        series = jobs[index].command.series
        group = [] of PointIncrementJob
        while index < jobs.size && jobs[index].cluster == cluster && jobs[index].command.series == series
          group << jobs[index]
          index += 1
        end
        process_point_increment_group(cluster, series, group)
      end
    end

    private def self.process_point_increment_group(cluster : Cluster, series : String, jobs : Array(PointIncrementJob)) : Nil
      error : Exception? = nil
      begin
        {% if flag?(:karma_profile_fast_increment) %}
          group_started = Time.instant
          lock_started = group_started
          Karma::FastIncrementProfile.record_size("fast_series_group_jobs", jobs.size)
        {% end %}
        Karma::State.synchronize_series_branches(cluster, series) do
          {% if flag?(:karma_profile_fast_increment) %}
            Karma::FastIncrementProfile.record_timer("fast_series_lock_wait", Karma::FastIncrementProfile.elapsed_ns(lock_started))
            preflight_started = Time.instant
          {% end %}
          tree = fast_tree(cluster, series)
          preflight_point_increment_group(tree, jobs)
          {% if flag?(:karma_profile_fast_increment) %}
            Karma::FastIncrementProfile.record_timer("fast_preflight", Karma::FastIncrementProfile.elapsed_ns(preflight_started))
          {% end %}
          entries = jobs.map do |job|
            command = job.command
            Karma::Wal::FastIncrementEntry.new(command.series, command.key, command.bucket, command.value)
          end
          {% if flag?(:karma_profile_fast_increment) %}
            wal_started = Time.instant
          {% end %}
          Karma::Wal.append_increments(entries)
          {% if flag?(:karma_profile_fast_increment) %}
            Karma::FastIncrementProfile.record_timer("fast_wal_append", Karma::FastIncrementProfile.elapsed_ns(wal_started))
            apply_started = Time.instant
          {% end %}

          tree = fast_tree_or_create(cluster, series)
          jobs.each do |job|
            command = job.command
            tree.increment(command.key, command.bucket, command.value)
          end
          {% if flag?(:karma_profile_fast_increment) %}
            Karma::FastIncrementProfile.record_timer("fast_cluster_apply", Karma::FastIncrementProfile.elapsed_ns(apply_started))
          {% end %}
        end
        {% if flag?(:karma_profile_fast_increment) %}
          Karma::FastIncrementProfile.record_timer("fast_group_total", Karma::FastIncrementProfile.elapsed_ns(group_started))
        {% end %}
      rescue ex
        error = ex
      end

      jobs.each { |job| job.result.send(error) }
    end

    private def self.preflight_point_increment_group(tree : Karma::BucketedCounter::Store?, jobs : Array(PointIncrementJob)) : Nil
      bucket_totals = {} of Tuple(UInt64, UInt64) => UInt64
      counter_totals = {} of UInt64 => UInt64

      jobs.each do |job|
        command = job.command
        counter = tree.try(&.get(command.key))
        bucket_key = {command.key, command.bucket}
        current_bucket = bucket_totals.fetch(bucket_key) do
          counter.try(&.table[command.bucket]?) || 0_u64
        end
        current_total = counter_totals.fetch(command.key) do
          counter.try(&.total) || 0_u64
        end

        if UInt64::MAX - current_bucket < command.value || UInt64::MAX - current_total < command.value
          raise Karma::Error.new("validation_error", "Counter overflow key=#{command.key} bucket=#{command.bucket}")
        end

        bucket_totals[bucket_key] = current_bucket + command.value
        counter_totals[command.key] = current_total + command.value
      end
    end

    private def self.apply_fast_increment(command : PointIncrement, cluster, persist : Bool, synchronize : Bool) : UInt64
      if synchronize
        Karma::State.synchronize_point(cluster, command.series, command.key) do
          apply_fast_increment(command, cluster, persist, synchronize: false)
        end
      else
        tree = fast_tree(cluster, command.series)
        counter = tree.try(&.get(command.key))
        if counter
          current = counter.table[command.bucket]? || 0_u64
          if UInt64::MAX - current < command.value || UInt64::MAX - counter.total < command.value
            raise Karma::Error.new("validation_error", "Counter overflow key=#{command.key} bucket=#{command.bucket}")
          end
        end

        if persist && Karma::Wal.enabled?
          Karma::Wal.append_increments([
            Karma::Wal::FastIncrementEntry.new(command.series, command.key, command.bucket, command.value),
          ])
        end

        if counter
          counter.increment(command.bucket, command.value)
        elsif tree
          tree.increment(command.key, command.bucket, command.value)
        else
          tree = fast_tree_or_create(cluster, command.series)
          tree.increment(command.key, command.bucket, command.value)
        end
      end

      command.value
    end

    private def self.fast_tree(cluster, series_name : String) : Karma::BucketedCounter::Store?
      Karma::State.synchronize_registry do
        cluster.trees[series_name]?
      end
    end

    private def self.fast_tree_required(series_name : String, cluster) : Karma::BucketedCounter::Store
      fast_tree(cluster, series_name) || raise Karma::Error.new("not_found", "Tree \"#{series_name}\" not found")
    end

    private def self.fast_tree_or_create(cluster, series_name : String) : Karma::BucketedCounter::Store
      Karma::State.synchronize_registry do
        cluster.trees[series_name] ||= Karma::BucketedCounter::Store.new
      end
    end

    private def self.apply(directive : Directive, cluster, persist : Bool, synchronize : Bool)
      if synchronize
        apply_synchronized(directive, cluster, persist)
      elsif Karma::Idempotency.eligible?(directive)
        Karma::Idempotency.execute(directive, use_persisted_timestamp: !persist) do
          apply_idempotent_mutation(directive, cluster, persist)
        end
      else
        Karma::Wal.append(directive) if persist && Karma::Wal.persist?(directive)
        COMMANDS[directive.command].call(directive, cluster)
      end
    end

    private def self.apply_synchronized(directive : Directive, cluster : Cluster, persist : Bool)
      case directive.command
      when "sum"
        Karma::State.synchronize_point(cluster, directive.series_name, directive.key_value) do
          apply(directive, cluster, persist, synchronize: false)
        end
      when "batch_sum"
        points = directive.keys.not_nil!.map { |key| {directive.series_name, key} }
        Karma::State.synchronize_points(cluster, points) do
          apply(directive, cluster, persist, synchronize: false)
        end
      when "multi_sum"
        points = directive.multi_sum_items.not_nil!.map { |item| {item.series, item.key} }
        Karma::State.synchronize_points(cluster, points) do
          apply(directive, cluster, persist, synchronize: false)
        end
      when "find"
        if directive.keyed?
          Karma::State.synchronize_point(cluster, directive.series_name, directive.key_value) do
            apply(directive, cluster, persist, synchronize: false)
          end
        else
          Karma::State.synchronize_series_branches(cluster, directive.series_name) do
            apply(directive, cluster, persist, synchronize: false)
          end
        end
      when "tree_info", "tree_keys", "tree_summary", "tree_top"
        Karma::State.synchronize_series_branches(cluster, directive.series_name) do
          apply(directive, cluster, persist, synchronize: false)
        end
      else
        Karma::State.synchronize do
          apply(directive, cluster, persist, synchronize: false)
        end
      end
    end

    private def self.apply_idempotent_mutation(directive : Directive, cluster, persist : Bool)
      return apply_idempotent_increment(directive, cluster, persist) if directive.command == "increment"

      preflight(directive, cluster)
      Karma::Wal.append(directive) if persist && Karma::Wal.persist?(directive)
      COMMANDS[directive.command].call(directive, cluster)
    end

    private def self.apply_idempotent_increment(directive : Directive, cluster, persist : Bool) : UInt64
      series_name = directive.series_name
      key = directive.key_value
      bucket = directive.write_bucket.value
      value = directive.write_value
      tree = cluster.trees[series_name]?
      counter = tree.try(&.get(key))

      if counter
        current = counter.table[bucket]? || 0_u64
        if UInt64::MAX - current < value || UInt64::MAX - counter.total < value
          raise Karma::Error.new("validation_error", "Counter overflow key=#{key} bucket=#{bucket}")
        end
      end

      Karma::Wal.append(directive) if persist && Karma::Wal.persist?(directive)

      if counter
        counter.increment(bucket, value)
      elsif tree
        tree.increment(key, bucket, value)
      else
        tree = Karma::BucketedCounter::Store.new
        cluster.trees[series_name] = tree
        tree.increment(key, bucket, value)
      end
    end

    private def self.preflight(directive : Directive, cluster) : Nil
      case directive.command
      when "increment"
        preflight_increment(directive, cluster)
      when "batch_add"
        tree = cluster.trees[directive.series_name]? || Karma::BucketedCounter::Store.new
        Commands::BatchAdd.preflight!(tree, directive.items.not_nil!)
      when "batch_set"
        tree = cluster.trees[directive.series_name]? || Karma::BucketedCounter::Store.new
        Commands::BatchSet.preflight!(tree, directive.items.not_nil!)
      when "batch_reset", "batch_delete_range"
        cluster.get(directive.series_name)
      end
    end

    private def self.preflight_increment(directive : Directive, cluster) : Nil
      tree = cluster.trees[directive.series_name]? || Karma::BucketedCounter::Store.new
      counter = tree.get(directive.key_value)
      current = counter.try(&.table[directive.write_bucket.value]?) || 0_u64
      if UInt64::MAX - current < directive.write_value
        raise Karma::Error.new("validation_error", "Counter overflow key=#{directive.key_value} bucket=#{directive.write_bucket.value}")
      end
    end

    private def self.enforce_role!(directive : Directive) : Nil
      return unless Karma.config.role == "slave"
      return if read_only?(directive)

      raise Karma::Error.new("forbidden", "Slave role cannot execute command #{directive.command}")
    end

    private def self.authenticate(directive : Directive) : Nil
      write_token = Karma.config.auth_token
      read_token = Karma.config.read_auth_token
      return if write_token.nil? && read_token.nil?
      return if write_token && directive.token == write_token
      return if read_token && directive.token == read_token && read_only?(directive)

      if read_token && directive.token == read_token
        raise Karma::Error.new("forbidden", "Read-only token cannot execute command #{directive.command}")
      end

      raise Karma::Error.new("unauthorized", "Unauthorized")
    end
  end
end
