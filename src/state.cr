module Karma
  module State
    GATE_MUTEX   = Sync::Mutex.new
    GATE_CHANGED = Sync::ConditionVariable.new(GATE_MUTEX)
    @@exclusive = false
    @@waiting_writers = 0
    @@active_readers = 0
    @@point_locks = {} of Tuple(String, UInt32) => Sync::Mutex
    @@registry_mutex = Sync::Mutex.new

    def self.synchronize(&)
      enter_exclusive
      begin
        yield
      ensure
        exit_exclusive
      end
    end

    # Coordinates a point operation with other operations for the same
    # serialized store branch while allowing independent branches to run in
    # parallel. Tree-wide operations use `synchronize` and therefore exclude
    # all point operations.
    def self.synchronize_point(cluster : Cluster, series : String, key : UInt64, &)
      synchronize_points(cluster, [{series, key}]) do
        yield
      end
    end

    # Acquires all serialized store branches for a group of point operations in
    # deterministic order, preventing lock inversions for multi-key reads.
    def self.synchronize_points(cluster : Cluster, points : Array(Tuple(String, UInt64)), &)
      enter_shared
      begin
        locks = synchronize_registry do
          points.map do |series, key|
            branches = cluster.trees[series]?.try(&.branches_num) || Karma::BucketedCounter::Store::DEFAULT_BRANCHES
            branch = (key % branches).to_u32
            {series, branch, point_lock(series, branch)}
          end
        end
        locks.sort_by! { |series, branch, _| {series, branch} }
        unique_locks = locks.map(&.[2]).uniq!
        synchronize_locks(unique_locks) do
          yield
        end
      ensure
        exit_shared
      end
    end

    # Excludes point operations for one series while allowing unrelated series
    # to continue running.
    def self.synchronize_series_branches(cluster : Cluster, series : String, &)
      enter_shared
      begin
        locks = synchronize_registry do
          branches = cluster.trees[series]?.try(&.branches_num) || Karma::BucketedCounter::Store::DEFAULT_BRANCHES
          Array.new(branches.to_i) { |branch| point_lock(series, branch.to_u32) }
        end
        synchronize_locks(locks) do
          yield
        end
      ensure
        exit_shared
      end
    end

    def self.synchronize_registry(&)
      @@registry_mutex.synchronize do
        yield
      end
    end

    private def self.point_lock(series : String, branch : UInt32) : Sync::Mutex
      GATE_MUTEX.synchronize do
        @@point_locks[{series, branch}] ||= Sync::Mutex.new
      end
    end

    private def self.synchronize_locks(locks : Array(Sync::Mutex), &)
      locks.each(&.lock)
      begin
        yield
      ensure
        locks.reverse_each(&.unlock)
      end
    end

    private def self.enter_exclusive : Nil
      GATE_MUTEX.synchronize do
        @@waiting_writers += 1
        begin
          while @@exclusive || @@active_readers > 0
            GATE_CHANGED.wait
          end
          @@exclusive = true
        ensure
          @@waiting_writers -= 1
        end
      end
    end

    private def self.exit_exclusive : Nil
      GATE_MUTEX.synchronize do
        @@exclusive = false
        GATE_CHANGED.broadcast
      end
    end

    private def self.enter_shared : Nil
      GATE_MUTEX.synchronize do
        while @@exclusive || @@waiting_writers > 0
          GATE_CHANGED.wait
        end
        @@active_readers += 1
      end
    end

    private def self.exit_shared : Nil
      GATE_MUTEX.synchronize do
        @@active_readers -= 1
        GATE_CHANGED.broadcast if @@active_readers == 0
      end
    end
  end
end
