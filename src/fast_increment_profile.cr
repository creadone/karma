require "json"

module Karma
  module FastIncrementProfile
    {% if flag?(:karma_profile_fast_increment) %}
      class TimerStat
        getter count : Int64 = 0_i64
        getter total_ns : Int64 = 0_i64
        getter max_ns : Int64 = 0_i64

        def record(ns : Int64) : Nil
          @count += 1
          @total_ns += ns
          @max_ns = ns if ns > @max_ns
        end

        def avg_ns : Float64
          count.zero? ? 0.0 : total_ns.to_f / count
        end

        def write_json(json : JSON::Builder) : Nil
          json.object do
            json.field "count", count
            json.field "total_ns", total_ns
            json.field "avg_ns", avg_ns
            json.field "max_ns", max_ns
          end
        end
      end

      class SizeStat
        getter count : Int64 = 0_i64
        getter total : Int64 = 0_i64
        getter max : Int32 = 0

        def record(size : Int32) : Nil
          @count += 1
          @total += size
          @max = size if size > @max
        end

        def avg : Float64
          count.zero? ? 0.0 : total.to_f / count
        end

        def write_json(json : JSON::Builder) : Nil
          json.object do
            json.field "count", count
            json.field "total", total
            json.field "avg", avg
            json.field "max", max
          end
        end
      end

      TIMER_NAMES = [
        "fast_channel_send",
        "fast_result_wait",
        "fast_total_wait",
        "fast_worker_drain",
        "fast_group_total",
        "fast_series_lock_wait",
        "fast_preflight",
        "fast_wal_append",
        "fast_cluster_apply",
        "wal_channel_send",
        "wal_result_wait",
        "wal_total_wait",
        "wal_lsn_mutex_wait",
        "wal_locked_total",
        "wal_prepare_io",
        "wal_serialize_write",
        "wal_flush_fsync",
        "wal_record_offsets",
      ]

      SIZE_NAMES = [
        "fast_worker_batch_jobs",
        "fast_series_group_jobs",
        "wal_writer_batch_jobs",
        "wal_writer_batch_entries",
      ]

      @@mutex = Sync::Mutex.new
      @@timers = {} of String => TimerStat
      @@sizes = {} of String => SizeStat

      def self.enabled? : Bool
        true
      end

      def self.reset : Nil
        @@mutex.synchronize do
          @@timers = {} of String => TimerStat
          @@sizes = {} of String => SizeStat
        end
      end

      def self.elapsed_ns(started_at : Time::Instant) : Int64
        (Time.instant - started_at).total_nanoseconds.to_i64
      end

      def self.record_timer(name : String, ns : Int64) : Nil
        @@mutex.synchronize do
          (@@timers[name] ||= TimerStat.new).record(ns)
        end
      end

      def self.record_size(name : String, size : Int32) : Nil
        @@mutex.synchronize do
          (@@sizes[name] ||= SizeStat.new).record(size)
        end
      end

      def self.to_json : String
        JSON.build do |json|
          write_json(json)
        end
      end

      def self.write_json(json : JSON::Builder) : Nil
        @@mutex.synchronize do
          json.object do
            json.field "enabled", true
            json.field "timers" do
              json.object do
                TIMER_NAMES.each do |name|
                  json.field name do
                    (@@timers[name]? || TimerStat.new).write_json(json)
                  end
                end
              end
            end
            json.field "sizes" do
              json.object do
                SIZE_NAMES.each do |name|
                  json.field name do
                    (@@sizes[name]? || SizeStat.new).write_json(json)
                  end
                end
              end
            end
          end
        end
      end
    {% else %}
      def self.enabled? : Bool
        false
      end

      def self.reset : Nil
      end

      def self.elapsed_ns(started_at : Time::Instant) : Int64
        0_i64
      end

      def self.record_timer(name : String, ns : Int64) : Nil
      end

      def self.record_size(name : String, size : Int32) : Nil
      end

      def self.to_json : String
        JSON.build do |json|
          json.object do
            json.field "enabled", false
          end
        end
      end
    {% end %}
  end
end
