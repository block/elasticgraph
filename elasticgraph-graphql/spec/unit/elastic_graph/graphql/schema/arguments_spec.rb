# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/graphql/schema/arguments"
require "graphql"

module ElasticGraph
  class GraphQL
    class Schema
      RSpec.describe Arguments do
        let(:graphql_schema) do
          ::GraphQL::Schema.from_definition(<<~GRAPHQL)
            scalar CustomScalar

            input NestedFilterInput {
              fooBar_bazzDazz: Int
              tags: [String!]
              nested: NestedFilterInput
              and: [NestedFilterInput]
              custom: CustomScalar
            }

            type Widget {
              id: ID!
              label(camelCaseArg: String): String
            }

            type Query {
              widgets(
                camelCaseField: Int
                filter: NestedFilterInput
                customScalar: CustomScalar
              ): [Widget!]!
              noArgs: String
            }
          GRAPHQL
        end

        let(:widgets_field) { graphql_schema.types.fetch("Query").fields.fetch("widgets") }
        let(:no_args_field) { graphql_schema.types.fetch("Query").fields.fetch("noArgs") }
        let(:nested_filter_type) { graphql_schema.types.fetch("NestedFilterInput") }

        describe ".build_argument_infos_by_owner and .to_schema_form" do
          let(:arg_infos_by_owner) do
            described_class.build_argument_infos_by_owner(graphql_schema.types.values)
          end
          let(:widgets_arg_infos) { arg_infos_by_owner.fetch(widgets_field) }

          it "builds frozen lookup hashes and shares EMPTY_HASH for argument-less fields" do
            expect(arg_infos_by_owner).to be_frozen
            expect(widgets_arg_infos).to be_frozen
            expect(arg_infos_by_owner.fetch(no_args_field)).to be(Arguments::EMPTY_HASH)
          end

          it "returns EMPTY_HASH for empty hashes and empty InputObject instances" do
            empty_input = nested_filter_type.new(nil, ruby_kwargs: {}, context: ::GraphQL::Query::NullContext.instance, defaults_used: nil)

            expect(described_class.to_schema_form({}, "widgets", widgets_arg_infos)).to be(Arguments::EMPTY_HASH)
            expect(
              described_class.to_schema_form(empty_input, "NestedFilterInput", arg_infos_by_owner.fetch(nested_filter_type))
            ).to be(Arguments::EMPTY_HASH)
          end

          it "converts nested hashes, InputObjects, cyclic arrays, nils, and custom scalars" do
            inner_input = nested_filter_type.new(
              nil,
              ruby_kwargs: {foo_bar_bazz_dazz: 7, tags: ["a", "b"]},
              context: ::GraphQL::Query::NullContext.instance,
              defaults_used: nil
            )
            outer_input = nested_filter_type.new(
              nil,
              ruby_kwargs: {
                foo_bar_bazz_dazz: 12,
                nested: nil,
                and: [inner_input, nil],
                custom: {unconverted_key: 1}
              },
              context: ::GraphQL::Query::NullContext.instance,
              defaults_used: nil
            )

            result = described_class.to_schema_form(
              {
                camel_case_field: 3,
                filter: outer_input,
                custom_scalar: {raw: true}
              },
              "widgets",
              widgets_arg_infos
            )

            expect(result).to eq({
              "camelCaseField" => 3,
              "filter" => {
                "fooBar_bazzDazz" => 12,
                "nested" => nil,
                "and" => [
                  {"fooBar_bazzDazz" => 7, "tags" => ["a", "b"]},
                  nil
                ],
                "custom" => {unconverted_key: 1}
              },
              "customScalar" => {raw: true}
            })
          end

          it "raises SchemaError with the owner's GraphQL name for unknown arguments" do
            expect {
              described_class.to_schema_form({unknown_arg: 1}, "widgets", widgets_arg_infos)
            }.to raise_error(Errors::SchemaError, a_string_including("unknown_arg", "widgets"))

            expect {
              described_class.to_schema_form({filter: {bogus_nested: 1}}, "widgets", widgets_arg_infos)
            }.to raise_error(Errors::SchemaError, a_string_including("bogus_nested", "NestedFilterInput"))
          end
        end
      end
    end
  end
end
