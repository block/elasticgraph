#!/usr/bin/env ruby
# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

# Benchmarks `Schema::Arguments.to_schema_form` before and after precomputing `{ keyword => ArgInfo }`
# lookup hashes at schema boot.
#
# Previously, `Schema::Arguments.to_schema_form` called `args_owner.arguments.values` and linearly
# scanned for `a.keyword == key` on every field resolution. In `graphql-ruby` 2.6.x, `#arguments`
# allocates a new Hash and runs `Warden.visible_entry?` over every field of every traversed
# `FilterInput` type.
#
# Compares the legacy implementation ("before") against the precomputed `ArgInfo` implementation
# ("after") both in isolated `args_to_schema_form` calls and end-to-end through `ElasticGraph::GraphQL`
# (with `GraphQL::Dataloader` and `GraphQL::Schema::Visibility`) against a stubbed datastore response.
#
# Run with:
#   bundle exec ruby benchmarks/graphql/arguments_to_schema_form.rb

require "benchmark/ips"
require "elastic_graph/datastore_core"
require "elastic_graph/graphql"
require "elastic_graph/graphql/aggregation/key"
require "elastic_graph/schema_artifacts/runtime_metadata/schema_element_names"
require "elastic_graph/schema_definition/api"
require "logger"
require "stringio"

module LegacyArguments
  def self.to_schema_form(args_value, args_owner)
    return args_value unless args_owner.respond_to?(:arguments)

    case args_value
    when ::Hash, ::GraphQL::Schema::InputObject
      arg_defns = args_owner.arguments.values
      acc = {}
      args_value.each do |key, value|
        arg_defn = arg_defns.find { |a| a.keyword == key } ||
          raise(ElasticGraph::Errors::SchemaError, "Cannot find an argument definition for #{key.inspect} on `#{args_owner.graphql_name}`")
        acc[arg_defn.name] = to_schema_form(value, arg_defn.type.unwrap)
      end
      acc
    when ::Array
      args_value.map { |v| to_schema_form(v, args_owner) }
    else
      args_value
    end
  end
end

class StubDatastoreClient
  def initialize(response_body)
    @response_body = response_body
  end

  def msearch(_request_body)
    {"responses" => [@response_body]}
  end
end

def build_schema_artifacts(extra_filterable_fields:)
  elements = ElasticGraph::SchemaArtifacts::RuntimeMetadata::SchemaElementNames.new(form: :snake_case)
  api = ElasticGraph::SchemaDefinition::API.new(elements, true, output: ::StringIO.new)

  api.object_type "ItemDetail" do |t|
    t.field "name", "String"
    t.field "category", "String"
  end

  api.object_type "LineItem" do |t|
    t.field "id", "ID!"
    t.field "item_detail", "ItemDetail"
    t.field "status", "String"
    t.field "kind", "String"
    extra_filterable_fields.times { |i| t.field "attr_#{i}", "String" }
  end

  api.object_type "Order" do |t|
    t.field "id", "ID!"
    t.field "merchant_id", "ID!"
    t.field "created_at", "DateTime!"
    t.field "line_items", "[LineItem!]!" do |f|
      f.mapping type: "nested"
    end
    t.index "orders"
  end

  api.results
end

def build_graphql(schema_artifacts:, response_body:, legacy_args: false)
  datastore_core = ElasticGraph::DatastoreCore.new(
    config: ElasticGraph::DatastoreCore::Config.from_parsed_yaml({
      "datastore" => {
        "clusters" => {"main" => {"backend" => "opensearch", "url" => "http://127.0.0.1:9200"}},
        "index_definitions" => {"orders" => {"query_cluster" => "main", "index_into_clusters" => ["main"]}}
      }
    }),
    schema_artifacts: schema_artifacts,
    clients_by_name: {"main" => StubDatastoreClient.new(response_body)},
    logger: ::Logger.new(::File::NULL)
  )

  graphql = ElasticGraph::GraphQL.new(config: ElasticGraph::GraphQL::Config.new, datastore_core: datastore_core)

  if legacy_args
    # Wrap the real adapter rather than duplicating `GraphQLAdapterBuilder`: replay legacy empty-args
    # conversion that `GraphQLAdapterBuilder` now short-circuits, and override `args_to_schema_form`
    # on fields for calls with arguments.
    wrapped_adapter = graphql.graphql_adapter.to_h do |type_name, fields_or_proc|
      if fields_or_proc.is_a?(::Hash) && !fields_or_proc.key?("coerce_input")
        wrapped_fields = fields_or_proc.to_h do |field_name, resolver_lambda|
          [field_name, lambda do |object, args, context|
            if args.empty? || (args.size == 1 && args.key?(:lookahead))
              graphql_field = context.elastic_graph_schema.field_named(type_name, field_name).graphql_field
              LegacyArguments.to_schema_form(args.key?(:lookahead) ? args.except(:lookahead) : args, graphql_field)
            end
            resolver_lambda.call(object, args, context)
          end]
        end
        [type_name, wrapped_fields]
      else
        [type_name, fields_or_proc]
      end
    end

    graphql = ElasticGraph::GraphQL.new(
      config: ElasticGraph::GraphQL::Config.new,
      datastore_core: datastore_core,
      graphql_adapter: wrapped_adapter
    )
    schema = graphql.schema
    schema.graphql_schema.types(visibility_profile: :boot).each_key do |type_name|
      schema.type_named(type_name).fields_by_name.each_value do |field|
        field.define_singleton_method(:args_to_schema_form) do |args|
          LegacyArguments.to_schema_form(args, @graphql_field)
        end
      end
    end
  else
    graphql.schema
  end

  graphql
end

def build_nested_agg_response(outer_buckets:, inner_buckets:)
  sub_agg_key = ElasticGraph::GraphQL::Aggregation::Key.encode(["order_aggregations", "line_items"])
  inner_agg_meta = {"grouping_fields" => ["line_items.item_detail.name"], "key_path" => ["key"], "merge_into_bucket" => {}}

  buckets = Array.new(outer_buckets) do |outer_idx|
    inner = Array.new(inner_buckets) { |i| {"key" => "item_#{outer_idx}_#{i}", "doc_count" => inner_buckets - i} }
    {
      "key" => {"created_at.as_date" => "2026-01-#{format("%02d", (outer_idx % 28) + 1)}"},
      "doc_count" => inner_buckets * 10,
      sub_agg_key => {
        "meta" => {"buckets_path" => ["filter", "terms"], "adapter" => "non_comp", "size" => inner_buckets},
        "doc_count" => inner_buckets * 10,
        "filter" => {
          "doc_count" => inner_buckets * 10,
          "terms" => {"meta" => inner_agg_meta, "doc_count_error_upper_bound" => 0, "sum_other_doc_count" => 0, "buckets" => inner}
        }
      }
    }
  end

  {
    "took" => 1,
    "timed_out" => false,
    "_shards" => {"total" => 1, "successful" => 1, "skipped" => 0, "failed" => 0},
    "hits" => {"total" => {"value" => outer_buckets * 10, "relation" => "eq"}, "hits" => []},
    "aggregations" => {"order_aggregations" => {"buckets" => buckets}}
  }
end

def nested_agg_query(filter_graphql)
  <<~GRAPHQL
    query NestedAgg {
      order_aggregations(filter: { merchant_id: { equal_to_any_of: ["m_1"] } }, first: 2000) {
        nodes {
          grouped_by { created_at { as_date(truncation_unit: DAY, time_zone: "UTC") } }
          sub_aggregations {
            line_items(filter: { #{filter_graphql} }, first: 10) {
              nodes {
                grouped_by { item_detail { name } }
                count_detail { approximate_value }
              }
            }
          }
        }
      }
    }
  GRAPHQL
end

def measure_allocations
  GC.start
  before = GC.stat(:total_allocated_objects)
  yield
  GC.stat(:total_allocated_objects) - before
end

def measure_median_ms(runs: 5)
  Array.new(runs) do
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
  end.sort[runs / 2]
end

schema_artifacts = build_schema_artifacts(extra_filterable_fields: 50)
response_body = build_nested_agg_response(outer_buckets: 2_000, inner_buckets: 10)
before_graphql = build_graphql(schema_artifacts: schema_artifacts, response_body: response_body, legacy_args: true)
after_graphql = build_graphql(schema_artifacts: schema_artifacts, response_body: response_body, legacy_args: false)

sub_agg_field = after_graphql.schema.field_named("OrderAggregationSubAggregations", "line_items")
sample_args = {
  filter: {
    all_of: [
      {status: {equal_to_any_of: ["COMPLETED", "SETTLED"]}},
      {not: {kind: {equal_to_any_of: ["GIFT_CARD", "REFUND"]}}},
      {
        any_of: [
          {attr_0: {equal_to_any_of: ["a", "b"]}},
          {attr_1: {equal_to_any_of: ["c", "d"]}},
          {item_detail: {category: {equal_to_any_of: ["food", "beverage"]}}}
        ]
      },
      {not: {attr_2: {equal_to_any_of: ["excluded"]}}}
    ]
  },
  first: 10
}

abort "Mismatch!" unless LegacyArguments.to_schema_form(sample_args, sub_agg_field.graphql_field) == sub_agg_field.args_to_schema_form(sample_args)

puts "=" * 78
puts "1. Single-call `args_to_schema_form` (50-field FilterInput, compound filter)"
puts "=" * 78
before_allocs = measure_allocations { LegacyArguments.to_schema_form(sample_args, sub_agg_field.graphql_field) }
after_allocs = measure_allocations { sub_agg_field.args_to_schema_form(sample_args) }
puts format("Allocations per call: before=%d, after=%d (%.1fx fewer)", before_allocs, after_allocs, before_allocs.to_f / after_allocs)

Benchmark.ips do |x|
  x.config(time: 3, warmup: 1)
  x.report("before (arguments.values + find)") { LegacyArguments.to_schema_form(sample_args, sub_agg_field.graphql_field) }
  x.report("after  (precomputed ArgInfo)") { sub_agg_field.args_to_schema_form(sample_args) }
  x.compare!
end

SIMPLE_FILTER = <<~GRAPHQL.strip
  status: { equal_to_any_of: ["COMPLETED"] }
  not: { kind: { equal_to_any_of: ["GIFT_CARD"] } }
GRAPHQL

COMPOUND_FILTER = <<~GRAPHQL.strip
  all_of: [
    { status: { equal_to_any_of: ["COMPLETED", "SETTLED"] } }
    { not: { kind: { equal_to_any_of: ["GIFT_CARD", "REFUND"] } } }
    {
      any_of: [
        { attr_0: { equal_to_any_of: ["a", "b"] } }
        { attr_1: { equal_to_any_of: ["c", "d"] } }
        { item_detail: { category: { equal_to_any_of: ["food", "beverage"] } } }
      ]
    }
    { not: { attr_2: { equal_to_any_of: ["excluded"] } } }
  ]
GRAPHQL

[
  ["2. End-to-end GraphQL execution — simple nested filter (2,000 x 10 buckets)", nested_agg_query(SIMPLE_FILTER)],
  ["3. End-to-end GraphQL execution — compound nested filter (2,000 x 10 buckets)", nested_agg_query(COMPOUND_FILTER)]
].each do |label, query_string|
  puts "\n#{"=" * 78}\n#{label}\n#{"=" * 78}"

  before_result = before_graphql.graphql_query_executor.execute(query_string).to_h
  after_result = after_graphql.graphql_query_executor.execute(query_string).to_h
  abort "Query errors or mismatch!" unless before_result["errors"].nil? && before_result == after_result

  2.times do
    before_graphql.graphql_query_executor.execute(query_string)
    after_graphql.graphql_query_executor.execute(query_string)
  end

  b_allocs = measure_allocations { before_graphql.graphql_query_executor.execute(query_string) }
  a_allocs = measure_allocations { after_graphql.graphql_query_executor.execute(query_string) }
  b_ms = measure_median_ms { before_graphql.graphql_query_executor.execute(query_string) }
  a_ms = measure_median_ms { after_graphql.graphql_query_executor.execute(query_string) }

  puts format("Median latency:     before=%7.1f ms | after=%7.1f ms | saved=%6.1f ms (%4.1f%% faster)", b_ms, a_ms, b_ms - a_ms, (b_ms - a_ms) / b_ms * 100.0)
  puts format("Object allocations: before=%10d | after=%10d | saved=%9d (%4.1f%% fewer)", b_allocs, a_allocs, b_allocs - a_allocs, (b_allocs - a_allocs).to_f / b_allocs * 100.0)
end
