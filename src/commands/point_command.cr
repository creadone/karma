module Karma
  module Commands
    # Immutable hot-path query passed between request and state layers.
    record PointSum, series : String, key : UInt64

    # Immutable hot-path mutation passed between request, state and WAL layers.
    record PointIncrement,
      series : String,
      key : UInt64,
      bucket : UInt64,
      value : UInt64

    alias PointCommand = PointSum | PointIncrement
  end
end
