# frozen_string_literal: true

# WebMock dedupes repeated query params with its default notation, so the flat-array examples switch it
# to :flat_array to see exactly what the client put on the wire.
module FlatArrayQuery
  def with_flat_array_query
    previous = WebMock::Config.instance.query_values_notation
    WebMock::Config.instance.query_values_notation = :flat_array
    yield
  ensure
    WebMock::Config.instance.query_values_notation = previous
  end
end

RSpec.configure { |config| config.include FlatArrayQuery }
