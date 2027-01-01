# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/graphql/aggregation/resolvers/node"
require "elastic_graph/graphql/datastore_query"
require "elastic_graph/graphql/resolvers/relay_connection/generic_adapter"

module ElasticGraph
  class GraphQL
    module Aggregation
      module Resolvers
        module RelayConnectionBuilder
          def self.build_from_search_response(query:, search_response:, schema:)
            build_from_buckets(query: query, parent_queries: [], schema: schema) do
              extract_buckets_from(search_response, for_query: query)
            end
          end

          def self.build_from_buckets(query:, parent_queries:, schema:, field_path: [], &build_buckets)
            GraphQL::Resolvers::RelayConnection::GenericAdapter.new(
              schema: schema,
              raw_nodes: raw_nodes_for(query, parent_queries, schema, field_path, &build_buckets),
              paginator: query.paginator,
              get_total_edge_count: -> {},
              edge_class: (_ = GraphQL::Resolvers::RelayConnection::GenericAdapter::Edge),
              to_sort_value: ->(node, decoded_cursor) do
                query.groupings.map do |grouping|
                  DatastoreQuery::Paginator::SortValue.new(
                    from_item: grouping.sort_value((_ = node).bucket.fetch("key").fetch(grouping.key)),
                    from_cursor: grouping.sort_value(decoded_cursor.sort_values.fetch(grouping.key)),
                    sort_direction: :asc # we don't yet support any alternate sorting.
                  )
                end
              end
            )
          end

          # Returns the results that the datastore reports for the computations of `query` over zero documents.
          def self.empty_computation_results_for(query)
            query.computations.to_h do |computation|
              [computation.key(aggregation_name: query.name), computation.function_adapter.empty_bucket_result]
            end
          end

          private_class_method def self.raw_nodes_for(query, parent_queries, schema, field_path)
            # The `DecodedCursor::SINGLETON` is a special case, so handle it here.
            return [] if query.paginator.paginated_from_singleton_cursor?

            yield.map do |bucket|
              Node.new(
                schema: schema,
                query: query,
                parent_queries: parent_queries,
                bucket: bucket,
                field_path: field_path
              )
            end
          end

          private_class_method def self.extract_buckets_from(search_response, for_query:)
            buckets = search_response.aggregations.dig(for_query.name, "buckets")
            return buckets if buckets

            # A grouped query gets no `buckets` when the response has no `aggregations`. That happens when the
            # datastore searched no shards (every index the query targets has been deleted), and when the query
            # is not sent to the datastore (for example, a `_typename` filter matches no type).
            return [] unless for_query.groupings.empty?

            [build_bucket(for_query, search_response)]
          end

          private_class_method def self.build_bucket(query, response)
            defaults = {
              "key" => {}, # : ::Hash[::String, untyped]
              "doc_count" => response.total_document_count(default: 0)
            }

            defaults
              .merge(empty_computation_results_for(query))
              .merge(response.aggregations)
          end
        end
      end
    end
  end
end
