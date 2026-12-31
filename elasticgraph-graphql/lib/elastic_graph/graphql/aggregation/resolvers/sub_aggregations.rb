# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/graphql/aggregation/composite_grouping_adapter"
require "elastic_graph/graphql/aggregation/field_path_encoder"
require "elastic_graph/graphql/aggregation/key"
require "elastic_graph/graphql/aggregation/non_composite_grouping_adapter"
require "elastic_graph/graphql/aggregation/resolvers/count_detail"
require "elastic_graph/graphql/decoded_cursor"
require "elastic_graph/graphql/resolvers/resolvable_value"
require "elastic_graph/support/hash_util"

module ElasticGraph
  class GraphQL
    module Aggregation
      module Resolvers
        class SubAggregations < ::Data.define(:schema, :sub_aggregations, :parent_queries, :sub_aggs_by_agg_key, :field_path)
          def resolve(field:, object:, args:, context:, lookahead:)
            path_segment = PathSegment.for(field: field, lookahead: lookahead)
            new_field_path = field_path + [path_segment]
            return with(field_path: new_field_path) unless field.type.elasticgraph_category == :nested_sub_aggregation_connection

            sub_agg_key = FieldPathEncoder.encode(new_field_path.map(&:name_in_graphql_query))
            sub_agg_query = Support::HashUtil.verbose_fetch(sub_aggregations, sub_agg_key).query

            RelayConnectionBuilder.build_from_buckets(
              query: sub_agg_query,
              parent_queries: parent_queries,
              schema: schema,
              field_path: new_field_path
            ) { extract_buckets(sub_agg_key, sub_agg_query, args) }
          end

          private

          def extract_buckets(aggregation_field_path, sub_agg_query, args)
            # When the client passes `first: 0`, we omit the sub-aggregation from the query body entirely,
            # and it won't be in `sub_aggs_by_agg_key`. Instead, we can just return an empty list of buckets.
            return [] if args[schema.element_names.first] == 0

            sub_agg_key = Key.encode(parent_queries.map(&:name) + [aggregation_field_path])

            # A zero-shard response omits sub-aggregations. Only synthesize them for an empty parent.
            # Missing data for a nonempty bucket should still raise.
            if sub_aggs_by_agg_key["doc_count"] == 0 && !sub_aggs_by_agg_key.key?(sub_agg_key)
              return empty_buckets_for(sub_agg_query)
            end

            sub_agg = Support::HashUtil.verbose_fetch(sub_aggs_by_agg_key, sub_agg_key) # : ::Hash[::String, untyped]
            meta = sub_agg.fetch("meta")

            # When the sub-aggregation node of the GraphQL query has a `filter` argument, the direct sub-aggregation returned by
            # the datastore will be the unfiltered sub-aggregation. To get the filtered sub-aggregation (the data our client
            # actually cares about), we have a sub-aggregation under that.
            #
            # To indicate this case, our query includes a `meta` field which tells us which sub-key has the actual data we care about in it:
            # - If grouping has been applied (leading to multiple buckets): `meta: {buckets_path: [path, to, bucket]}`
            # - If no grouping has been applied (leading to a single bucket): `meta: {bucket_path: [path, to, bucket]}`
            if (buckets_path = meta["buckets_path"])
              bucket_adapter = BUCKET_ADAPTERS.fetch(sub_agg.dig("meta", "adapter"))
              bucket_adapter.prepare_response_buckets(sub_agg, buckets_path, meta)
            else
              singleton_bucket =
                if (bucket_path = meta["bucket_path"])
                  sub_agg.dig(*bucket_path)
                else
                  sub_agg
                end

              [SINGLETON_BUCKET_DEFAULTS.merge(singleton_bucket)]
            end
          end

          # Returns the buckets that the datastore reports for `sub_agg_query` over zero documents.
          def empty_buckets_for(sub_agg_query)
            return [] unless sub_agg_query.groupings.empty?

            empty_computation_results = RelayConnectionBuilder.empty_computation_results_for(sub_agg_query)
            [SINGLETON_BUCKET_DEFAULTS.merge("doc_count" => 0).merge(empty_computation_results)]
          end

          BUCKET_ADAPTERS = [CompositeGroupingAdapter, NonCompositeGroupingAdapter].to_h do |adapter|
            [adapter.meta_name, adapter]
          end

          SINGLETON_BUCKET_DEFAULTS = {
            # When we have a single ungrouped bucket, we never have any error on the `doc_count`.
            # Our resolver logic expects it to be present, though.
            "doc_count_error_upper_bound" => 0,
            # Our resolver logic expects a `key` as it gets used by the `PageInfo` resolver when that's requested.
            "key" => {}
          }
        end
      end
    end
  end
end
