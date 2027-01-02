# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

module ElasticGraph
  class GraphQL
    # Class used to track details of what happens during a single GraphQL query for the purposes of logging.
    # Here we use `Struct` instead of `Data` specifically because it is designed to be mutable.
    class QueryDetailsTracker < Struct.new(
      :shard_routing_values,
      :search_index_expressions,
      :query_counts_per_datastore_request,
      :datastore_query_server_duration_ms,
      :datastore_query_client_duration_ms,
      :queried_shard_count,
      :extension_data,
      :mutex
    )
      def self.empty
        new(
          shard_routing_values: ::Set.new,
          search_index_expressions: ::Set.new,
          query_counts_per_datastore_request: [],
          datastore_query_server_duration_ms: 0,
          datastore_query_client_duration_ms: 0,
          queried_shard_count: 0,
          extension_data: {},
          mutex: ::Thread::Mutex.new
        )
      end

      def record_datastore_queries_for_single_request(queries)
        mutex.synchronize do
          shard_routing_values.merge(queries.flat_map { |q| q.shard_routing_values || [] })
          search_index_expressions.merge(queries.map { |q| q.search_index_expression.to_s })
          query_counts_per_datastore_request << queries.size
          counts = extension_data["field_retrieval_counts"] ||= {}
          queries.each do |query|
            reason = query.field_retrieval_plan.reason
            counts[reason] = counts.fetch(reason, 0) + 1
          end
        end
      end

      def record_datastore_query_metrics(client_duration_ms:, server_duration_ms:, queried_shard_count:)
        mutex.synchronize do
          self.datastore_query_client_duration_ms += client_duration_ms
          self.datastore_query_server_duration_ms += server_duration_ms if server_duration_ms
          self.queried_shard_count += queried_shard_count
        end
      end

      # Indicates how long was spent on transport between the client and the datastore server, including
      # network time, JSON serialization time, etc.
      def datastore_request_transport_duration_ms
        datastore_query_client_duration_ms - datastore_query_server_duration_ms
      end

      # Allows extensions to set custom data that will be included in the query duration log.
      def []=(key, value)
        mutex.synchronize do
          extension_data[key] = value
        end
      end
    end
  end
end
