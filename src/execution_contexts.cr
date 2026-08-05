module Karma
  # Owns the execution contexts used by a running Karma process.
  class ExecutionContexts
    getter network : Fiber::ExecutionContext::Parallel
    getter data : Fiber::ExecutionContext::Parallel
    getter replication : Fiber::ExecutionContext::Concurrent

    def initialize(workers : Int32)
      @network = Fiber::ExecutionContext.default
      @data = Fiber::ExecutionContext::Parallel.new("karma-data", workers)
      @replication = Fiber::ExecutionContext::Concurrent.new("karma-replication")
    end
  end
end
