# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/graphql/resolvers/graphql_adapter_builder"

module ElasticGraph
  class GraphQL
    module Resolvers
      RSpec.describe GraphQLAdapterBuilder do
        before(:context) do
          list_resolver = Class.new do
            def initialize(elasticgraph_graphql:, config:)
            end

            def resolve(field:, object:, args:, context:)
              ["a", "b", "c", "d"]
            end
          end

          with_lookahead_resolver = Class.new do
            def initialize(elasticgraph_graphql:, config:)
            end

            def resolve(field:, object:, args:, context:, lookahead:)
              "#{object}:#{args.inspect}"
            end
          end

          without_lookahead_resolver = Class.new do
            def initialize(elasticgraph_graphql:, config:)
            end

            def resolve(field:, object:, args:, context:)
              "#{object}:#{args.inspect}"
            end
          end

          ::Object.const_set(:AdapterBuilderTestListResolver, list_resolver)
          ::Object.const_set(:AdapterBuilderTestWithLookaheadResolver, with_lookahead_resolver)
          ::Object.const_set(:AdapterBuilderTestWithoutLookaheadResolver, without_lookahead_resolver)
        end

        after(:context) do
          # standard:disable RSpec/RemoveConst
          [
            :AdapterBuilderTestListResolver,
            :AdapterBuilderTestWithLookaheadResolver,
            :AdapterBuilderTestWithoutLookaheadResolver
          ].each { |name| ::Object.send(:remove_const, name) }
          # standard:enable RSpec/RemoveConst
        end

        before do
          # Stub the `require` call `register_graphql_resolver` triggers for `defined_at:`. If we allow
          # it to load this spec file it'll mess with our reported code coverage.
          allow(SchemaArtifacts::RuntimeMetadata::GraphQLResolver.without_lookahead_loader).to receive(:require)
          allow(SchemaArtifacts::RuntimeMetadata::GraphQLResolver.with_lookahead_loader).to receive(:require)
        end

        let(:graphql) do
          build_graphql(schema_definition: lambda do |s|
            s.register_graphql_resolver :test_list, AdapterBuilderTestListResolver, defined_at: __FILE__
            s.register_graphql_resolver :test_with_lookahead, AdapterBuilderTestWithLookaheadResolver, defined_at: __FILE__
            s.register_graphql_resolver :test_without_lookahead, AdapterBuilderTestWithoutLookaheadResolver, defined_at: __FILE__

            s.object_type "Widget" do |t|
              t.field "id", "ID!"
              t.field "name", "String"
              t.index "widgets"
            end

            s.object_type "Bucket" do |t|
              t.field "with_lookahead_args", "String", graphql_only: true do |f|
                f.argument "filter", "WidgetFilterInput"
                f.argument "first", "Int"
                f.resolve_with :test_with_lookahead
              end

              t.field "with_lookahead_no_args", "String", graphql_only: true do |f|
                f.resolve_with :test_with_lookahead
              end

              t.field "without_lookahead_args", "String", graphql_only: true do |f|
                f.argument "filter", "WidgetFilterInput"
                f.argument "first", "Int"
                f.resolve_with :test_without_lookahead
              end

              t.field "without_lookahead_no_args", "String", graphql_only: true do |f|
                f.resolve_with :test_without_lookahead
              end
            end

            s.on_root_query_type do |t|
              t.field "buckets", "[Bucket!]!", graphql_only: true do |f|
                f.resolve_with :test_list
              end
            end
          end)
        end

        it "skips schema-form argument conversion for argument-less resolutions and converts fields with args" do
          schema = graphql.schema
          with_args_field = schema.field_named("Bucket", "with_lookahead_args")
          with_no_args_field = schema.field_named("Bucket", "with_lookahead_no_args")
          without_args_field = schema.field_named("Bucket", "without_lookahead_args")
          without_no_args_field = schema.field_named("Bucket", "without_lookahead_no_args")

          allow(with_args_field).to receive(:args_to_schema_form).and_call_original
          allow(with_no_args_field).to receive(:args_to_schema_form).and_call_original
          allow(without_args_field).to receive(:args_to_schema_form).and_call_original
          allow(without_no_args_field).to receive(:args_to_schema_form).and_call_original

          result = graphql.graphql_query_executor.execute(<<~GRAPHQL).to_h
            {
              buckets {
                a: with_lookahead_args(filter: { name: { equal_to_any_of: ["alpha"] } }, first: 10)
                b: with_lookahead_args(filter: { name: { equal_to_any_of: ["beta"] } }, first: 20)
                with_lookahead_no_args
                c: without_lookahead_args(filter: { name: { equal_to_any_of: ["alpha"] } }, first: 10)
                d: without_lookahead_args(filter: { name: { equal_to_any_of: ["beta"] } }, first: 20)
                without_lookahead_no_args
              }
            }
          GRAPHQL

          expect(result["errors"]).to be_nil
          expect(result.dig("data", "buckets").size).to eq(4)
          expect(result.dig("data", "buckets", 0)).to eq({
            "a" => %(a:{"filter" => {"name" => {"equal_to_any_of" => ["alpha"]}}, "first" => 10}),
            "b" => %(a:{"filter" => {"name" => {"equal_to_any_of" => ["beta"]}}, "first" => 20}),
            "with_lookahead_no_args" => "a:{}",
            "c" => %(a:{"filter" => {"name" => {"equal_to_any_of" => ["alpha"]}}, "first" => 10}),
            "d" => %(a:{"filter" => {"name" => {"equal_to_any_of" => ["beta"]}}, "first" => 20}),
            "without_lookahead_no_args" => "a:{}"
          })

          # Argument-less fields skip conversion completely (both with and without lookahead).
          expect(with_no_args_field).not_to have_received(:args_to_schema_form)
          expect(without_no_args_field).not_to have_received(:args_to_schema_form)
          # Fields with arguments still convert accurately on every bucket.
          expect(with_args_field).to have_received(:args_to_schema_form).exactly(8).times
          expect(without_args_field).to have_received(:args_to_schema_form).exactly(8).times
        end

        it "does not treat a single non-lookahead argument as empty on lookahead resolvers" do
          resolver_lambda = graphql.graphql_adapter.fetch("Bucket").fetch("with_lookahead_args")
          context = instance_double(QueryContext, matching_lookahead_error: nil, elastic_graph_schema: graphql.schema)

          expect(resolver_lambda.call("a", {first: 10}, context)).to eq(%(a:{"first" => 10}))
        end
      end
    end
  end
end
