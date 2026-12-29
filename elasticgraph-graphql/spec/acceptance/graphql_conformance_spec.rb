# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require_relative "elasticgraph_graphql_acceptance_support"

module ElasticGraph
  RSpec.describe "ElasticGraph::GraphQL--GraphQL conformance" do
    include_context "ElasticGraph GraphQL acceptance support"

    with_both_casing_forms do
      let(:amount_cents) { case_correctly("amount_cents") }
      let(:order_by) { case_correctly("order_by") }
      let(:equal_to_any_of) { case_correctly("equal_to_any_of") }
      let(:aggregated_values) { case_correctly("aggregated_values") }
      let(:widget_aggregations) { case_correctly("widget_aggregations") }
      let(:approximate_sum) { case_correctly("approximate_sum") }
      let(:approximate_avg) { case_correctly("approximate_avg") }
      let(:exact_min) { case_correctly("exact_min") }
      let(:exact_max) { case_correctly("exact_max") }
      let(:created_at) { case_correctly("created_at") }
      let(:created_on) { case_correctly("created_on") }
      let(:created_at_time_of_day) { case_correctly("created_at_time_of_day") }
      let(:weight_in_ng) { case_correctly("weight_in_ng") }
      let(:weight_in_ng_str) { case_correctly("weight_in_ng_str") }

      describe "fragment and repeated-field merging" do
        before do
          index_records(
            build(:widget, id: "w1", name: "Alpha", amount_cents: 100, options: build(:widget_options, size: "SMALL", color: "RED")),
            build(:widget, id: "w2", name: "Beta", amount_cents: 300, options: build(:widget_options, size: "LARGE", color: "BLUE"))
          )
        end

        it "merges named fragments, inline fragments, and repeated selections on search results" do
          response = call_graphql_query(<<~QUERY)
            query {
              widgets(#{order_by}: [#{amount_cents}_ASC]) {
                nodes {
                  ...WidgetSummary
                  ... on Widget {
                    name
                    options { color }
                  }
                  ... on NamedEntity {
                    id
                    name
                  }
                }
                nodes {
                  #{amount_cents}
                }
              }
            }

            fragment WidgetSummary on Widget {
              id
              options { size }
            }
          QUERY

          expect(response.fetch("data").fetch("widgets").fetch("nodes")).to eq([
            {
              "id" => "w1",
              "name" => "Alpha",
              amount_cents => 100,
              "options" => {"size" => enum_value("SMALL"), "color" => enum_value("RED")}
            },
            {
              "id" => "w2",
              "name" => "Beta",
              amount_cents => 300,
              "options" => {"size" => enum_value("LARGE"), "color" => enum_value("BLUE")}
            }
          ])
        end

        it "merges repeated and fragment-spread aggregated_values selections" do
          response = call_graphql_query(<<~QUERY)
            query {
              #{widget_aggregations} {
                nodes {
                  count
                  #{aggregated_values} {
                    #{amount_cents} { #{approximate_sum} }
                  }
                  #{aggregated_values} {
                    #{amount_cents} { #{approximate_avg} }
                  }
                  ...WidgetMinMax
                }
              }
            }

            fragment WidgetMinMax on #{apply_derived_type_customizations("WidgetAggregation")} {
              #{aggregated_values} {
                #{amount_cents} { #{exact_min} #{exact_max} }
              }
            }
          QUERY

          expect(response.fetch("data").fetch(widget_aggregations).fetch("nodes")).to eq([
            {
              "count" => 2,
              aggregated_values => {
                amount_cents => {
                  approximate_sum => 400.0,
                  approximate_avg => 200.0,
                  exact_min => 100,
                  exact_max => 300
                }
              }
            }
          ])
        end
      end

      describe "variables round-trip" do
        let(:target_timestamp) { "2020-06-15T12:30:00.000Z" }
        let(:target_date) { "2020-06-15" }
        let(:target_local_time) { "12:30:00" }
        let(:target_long_int) { 9_007_199_254_740_993 }
        let(:target_long_str) { target_long_int.to_s }
        let(:target_json_safe_long) { 1_234_567_890_123 }
        let(:target_metadata) { {"k" => [1, true, "v"]} }

        before do
          index_records(
            build(
              :widget,
              id: "w1",
              name: "Alpha",
              amount_cents: 100,
              created_at: target_timestamp,
              created_on: target_date,
              created_at_time_of_day: target_local_time,
              weight_in_ng_str: target_long_int,
              weight_in_ng: target_json_safe_long,
              metadata: target_metadata,
              options: build(:widget_options, size: "SMALL", color: "RED"),
              tags: ["alpha", "beta"]
            ),
            build(
              :widget,
              id: "w2",
              name: nil,
              amount_cents: 200,
              created_at: "2020-07-01T00:00:00.000Z",
              created_on: "2020-07-01",
              created_at_time_of_day: "00:00:00",
              weight_in_ng_str: 10,
              weight_in_ng: 10,
              metadata: {"other" => true},
              options: build(:widget_options, size: "LARGE", color: "BLUE"),
              tags: ["gamma"]
            )
          )
        end

        it "round-trips custom scalars, enums, lists, and input objects through variables", :expect_index_exclusions do
          size_input_type = apply_derived_type_customizations("SizeInput")
          filter_input_type = apply_derived_type_customizations("WidgetFilterInput")

          scalar_query = <<~QUERY
            query(
              $longStr: LongString!
              $jsonSafeLong: JsonSafeLong!
              $metadata: Untyped
              $createdOn: Date!
              $createdAt: DateTime!
              $localTime: LocalTime!
              $size: #{size_input_type}!
              $tags: [String!]!
            ) {
              widgets(filter: {
                #{weight_in_ng_str}: { #{equal_to_any_of}: [$longStr] }
                #{weight_in_ng}: { #{equal_to_any_of}: [$jsonSafeLong] }
                metadata: { #{equal_to_any_of}: [$metadata] }
                #{created_on}: { #{equal_to_any_of}: [$createdOn] }
                #{created_at}: { #{equal_to_any_of}: [$createdAt] }
                #{created_at_time_of_day}: { #{equal_to_any_of}: [$localTime] }
                options: { size: { #{equal_to_any_of}: [$size] } }
                tags: { #{case_correctly("any_satisfy")}: { #{equal_to_any_of}: $tags } }
              }) {
                nodes {
                  id
                  #{weight_in_ng_str}
                  #{weight_in_ng}
                  metadata
                  #{created_on}
                  #{created_at}
                  #{created_at_time_of_day}
                  options { size }
                  tags
                }
              }
            }
          QUERY

          scalar_response = call_graphql_query(scalar_query, variables: {
            "longStr" => target_long_str,
            "jsonSafeLong" => target_json_safe_long,
            "metadata" => target_metadata,
            "createdOn" => target_date,
            "createdAt" => target_timestamp,
            "localTime" => target_local_time,
            "size" => enum_value("SMALL"),
            "tags" => ["alpha"]
          })

          expect(scalar_response.fetch("data").fetch("widgets").fetch("nodes")).to eq([
            {
              "id" => "w1",
              weight_in_ng_str => target_long_str,
              weight_in_ng => target_json_safe_long,
              "metadata" => target_metadata,
              created_on => target_date,
              created_at => target_timestamp,
              created_at_time_of_day => target_local_time,
              "options" => {"size" => enum_value("SMALL")},
              "tags" => ["alpha", "beta"]
            }
          ])

          input_object_response = call_graphql_query(
            "query($filter: #{filter_input_type}) { widgets(filter: $filter) { nodes { id } } }",
            variables: {"filter" => {"name" => {equal_to_any_of => ["Alpha"]}}}
          )
          expect(input_object_response.fetch("data").fetch("widgets").fetch("nodes")).to eq([{"id" => "w1"}])
        end

        it "applies defaults for omitted non-null variables and handles explicit null variables" do
          filter_input_type = apply_derived_type_customizations("WidgetFilterInput")

          default_response = call_graphql_query(
            "query($first: Int! = 1) { widgets(first: $first, #{order_by}: [#{amount_cents}_ASC]) { nodes { id } } }",
            variables: {}
          )
          expect(default_response.fetch("data").fetch("widgets").fetch("nodes")).to eq([{"id" => "w1"}])

          explicit_null_field_response = call_graphql_query(
            "query($name: String) { widgets(filter: { name: { #{equal_to_any_of}: [$name] } }) { nodes { id name } } }",
            variables: {"name" => nil}
          )
          expect(explicit_null_field_response.fetch("data").fetch("widgets").fetch("nodes")).to eq([
            {"id" => "w2", "name" => nil}
          ])

          explicit_null_filter_response = call_graphql_query(
            "query($filter: #{filter_input_type}) { widgets(filter: $filter, #{order_by}: [#{amount_cents}_ASC]) { nodes { id } } }",
            variables: {"filter" => nil}
          )
          expect(explicit_null_filter_response.fetch("data").fetch("widgets").fetch("nodes")).to eq([
            {"id" => "w1"},
            {"id" => "w2"}
          ])
        end
      end

      describe "validation matrix" do
        it "rejects invalid queries and variables before calling the datastore and omits the data key" do
          cases = {
            unique_input_field_names: {
              query: "query { widgets(filter: { name: { #{equal_to_any_of}: [\"a\"] }, name: { #{equal_to_any_of}: [\"b\"] } }) { nodes { id } } }",
              variables: {},
              snippet: "There can be only one input field named"
            },
            fields_in_set_can_merge: {
              query: "query { widgets { nodes { x: id x: #{amount_cents} } } }",
              variables: {},
              snippet: "Field 'x' has a field conflict"
            },
            no_undefined_variables: {
              query: "query { widgets(first: $undefinedFirst) { nodes { id } } }",
              variables: {},
              snippet: "undefinedFirst"
            },
            known_directives: {
              query: "query { widgets @unknownDirective { nodes { id } } }",
              variables: {},
              snippet: "unknownDirective"
            },
            strict_enum_literal: {
              query: "query { widgets(filter: { options: { size: { #{equal_to_any_of}: [\"#{enum_value("SMALL")}\"] } } }) { nodes { id } } }",
              variables: {},
              snippet: "invalid value"
            },
            missing_required_variable: {
              query: "query($first: Int!) { widgets(first: $first) { nodes { id } } }",
              variables: {},
              snippet: "Variable $first of type Int! was provided invalid value",
              exact_error_count: 1
            },
            invalid_required_variable: {
              query: "query($first: Int!) { widgets(first: $first) { nodes { id } } }",
              variables: {"first" => "not-an-int"},
              snippet: "Variable $first of type Int! was provided invalid value",
              exact_error_count: 1
            },
            invalid_cursor_literal: {
              query: "query { widgets(after: 123) { nodes { id } } }",
              variables: {},
              snippet: "Expected type '#{cursor_type}'"
            }
          }

          cases.each do |name, spec|
            response = nil

            expect {
              expect {
                response = call_graphql_query(spec.fetch(:query), variables: spec.fetch(:variables), allow_errors: true)
              }.to make_no_datastore_calls("main")
            }.to log_warning(a_string_including(spec.fetch(:snippet)))

            expect(response.key?("data")).to be(false), "expected #{name} to omit `data`, got: #{response.inspect}"
            expect(response["errors"]).to be_an(::Array).and(satisfy { |e| !e.empty? }), "expected #{name} to return errors"
            expect(response["errors"].map { |e| e.fetch("message") }.join("\n")).to include(spec.fetch(:snippet))

            if (expected_count = spec[:exact_error_count])
              expect(response["errors"].size).to eq(expected_count), "expected #{name} to produce #{expected_count} error(s), got: #{response["errors"].inspect}"
            end
          end
        end
      end

      describe "error null bubbling and partial data preservation" do
        it "bubbles null to the nearest nullable ancestor for missing non-null fields per Spec 6.4.4" do
          # Nullable nested object (`cost: Money`) with missing non-null child (`currency: String!`)
          # bubbles null only to `cost: nil`, preserving sibling `id`.
          index_into(
            graphql,
            build(:widget, id: "w-bad-cost", amount_cents: 100, cost: {currency: nil, amount_cents: 50})
          )

          nested_response = nil
          expect {
            nested_response = call_graphql_query(<<~QUERY, allow_errors: true)
              query {
                widgets(filter: { id: { #{equal_to_any_of}: ["w-bad-cost"] } }) {
                  nodes {
                    id
                    cost { currency }
                  }
                }
              }
            QUERY
          }.to log_warning(a_string_including("Cannot return null for non-nullable field Money.currency"))

          expect(nested_response.fetch("data")).to eq({
            "widgets" => {"nodes" => [{"id" => "w-bad-cost", "cost" => nil}]}
          })
          expect(nested_response.fetch("errors")).to contain_exactly(a_hash_including(
            "path" => ["widgets", "nodes", 0, "cost", "currency"]
          ))

          # Missing non-null field on `Widget` (`amount_cents: Int!`) bubbles through non-null
          # `nodes: [Widget!]!` to nullable `Query.widgets: nil`.
          index_into(
            graphql,
            build(:widget, id: "w-bad-amount", amount_cents: nil)
          )

          bubbled_response = nil
          expect {
            bubbled_response = call_graphql_query(<<~QUERY, allow_errors: true)
              query {
                widgets(filter: { id: { #{equal_to_any_of}: ["w-bad-amount"] } }) {
                  nodes {
                    id
                    #{amount_cents}
                  }
                }
              }
            QUERY
          }.to log_warning(a_string_including("Cannot return null for non-nullable field Widget.#{amount_cents}"))

          expect(bubbled_response.fetch("data")).to eq({"widgets" => nil})
          expect(bubbled_response.fetch("errors")).to contain_exactly(a_hash_including(
            "path" => ["widgets", "nodes", 0, amount_cents]
          ))
        end

        it "preserves partial parent data when a nested relationship fails" do
          index_records(
            build(:widget, id: "w1", name: "Alpha", amount_cents: 100)
          )

          response = nil
          expect {
            response = call_graphql_query(<<~QUERY, allow_errors: true)
              query {
                widgets(filter: { id: { #{equal_to_any_of}: ["w1"] } }) {
                  nodes {
                    id
                    name
                    components(first: -1) {
                      nodes { id }
                    }
                  }
                }
              }
            QUERY
          }.to log_warning(a_string_including("`first` cannot be negative, but is -1."))

          expect(response.fetch("data")).to eq({
            "widgets" => {
              "nodes" => [
                {"id" => "w1", "name" => "Alpha", "components" => nil}
              ]
            }
          })
          expect(response.fetch("errors")).to contain_exactly(a_hash_including(
            "message" => "`first` cannot be negative, but is -1."
          ))
        end
      end

      describe "introspection" do
        it "supports queryType fields, nested __typename on introspection types, specifiedByURL, and isOneOf" do
          response = call_graphql_query(<<~QUERY)
            query {
              __schema {
                __typename
                queryType {
                  __typename
                  name
                  fields {
                    __typename
                    name
                  }
                }
                directives {
                  __typename
                  name
                  args {
                    __typename
                    name
                  }
                }
              }
              scalarType: __type(name: "DateTime") {
                __typename
                name
                kind
                specifiedByURL
                isOneOf
              }
              enumType: __type(name: "Size") {
                __typename
                enumValues {
                  __typename
                  name
                }
              }
            }
          QUERY

          data = response.fetch("data")
          schema_data = data.fetch("__schema")
          expect(schema_data.fetch("__typename")).to eq("__Schema")
          expect(schema_data.fetch("queryType").fetch("__typename")).to eq("__Type")
          expect(schema_data.fetch("queryType").fetch("name")).to eq("Query")

          query_fields = schema_data.fetch("queryType").fetch("fields")
          expect(query_fields.map { |f| f.fetch("__typename") }.uniq).to eq(["__Field"])
          expect(query_fields.map { |f| f.fetch("name") }).to include("widgets", widget_aggregations)

          expect(schema_data.fetch("directives").map { |d| d.fetch("__typename") }.uniq).to eq(["__Directive"])
          expect(schema_data.fetch("directives").flat_map { |d| d.fetch("args") }.map { |a| a.fetch("__typename") }.uniq).to eq(["__InputValue"])

          expect(data.fetch("scalarType")).to eq({
            "__typename" => "__Type",
            "name" => "DateTime",
            "kind" => "SCALAR",
            "specifiedByURL" => nil,
            "isOneOf" => false
          })
          expect(data.fetch("enumType").fetch("enumValues").map { |v| v.fetch("__typename") }.uniq).to eq(["__EnumValue"])
        end
      end
    end

    describe "introspection of @specifiedBy, @oneOf, and all four @deprecated locations" do
      let(:custom_graphql) do
        build_graphql(schema_definition: ->(schema) do
          schema.scalar_type "SpecScalar" do |s|
            s.json_schema type: "string"
            s.mapping type: "keyword"
            s.directive "specifiedBy", url: "https://example.com/spec-scalar"
          end

          schema.enum_type "ItemStatus" do |e|
            e.value "ACTIVE"
            e.value "LEGACY" do |v|
              v.directive "deprecated", reason: "Use ACTIVE"
            end
          end

          schema.object_type "Item" do |t|
            t.root_query_fields plural: "items"
            t.field "id", "ID!"
            t.field "status", "ItemStatus"
            t.field "spec_value", "SpecScalar"
            t.field "old_label", "String" do |f|
              f.directive "deprecated", reason: "Use id"
              f.customize_filter_field do |ff|
                ff.directive "deprecated", reason: "Filter by id instead"
              end
            end
            t.field "lookup", "String" do |f|
              f.argument "legacy_arg", "String" do |a|
                a.directive "deprecated", reason: "No longer supported"
              end
              f.argument "active_arg", "String"
            end
            t.customize_derived_types("ItemFilterInput") do |dt|
              dt.directive "oneOf"
            end
            t.index "items"
          end
        end)
      end

      it "exposes specifiedByURL and isOneOf on scalars and input objects" do
        response = call_graphql_query(<<~QUERY, gql: custom_graphql)
          query {
            specScalar: __type(name: "SpecScalar") {
              __typename
              name
              specifiedByURL
            }
            oneOf: __type(name: "ItemFilterInput") {
              __typename
              name
              isOneOf
            }
          }
        QUERY

        data = response.fetch("data")
        expect(data.fetch("specScalar")).to eq({
          "__typename" => "__Type",
          "name" => "SpecScalar",
          "specifiedByURL" => "https://example.com/spec-scalar"
        })
        expect(data.fetch("oneOf")).to eq({
          "__typename" => "__Type",
          "name" => "ItemFilterInput",
          "isOneOf" => true
        })
      end

      it "exposes deprecation metadata across fields, enum values, arguments, and input fields" do
        response = call_graphql_query(<<~QUERY, gql: custom_graphql)
          query {
            filterInput: __type(name: "ItemFilterInput") {
              activeInputFields: inputFields(includeDeprecated: false) { name }
              allInputFields: inputFields(includeDeprecated: true) { name isDeprecated deprecationReason }
            }
            status: __type(name: "ItemStatus") {
              activeValues: enumValues(includeDeprecated: false) { name }
              allValues: enumValues(includeDeprecated: true) { name isDeprecated deprecationReason }
            }
            item: __type(name: "Item") {
              activeFields: fields(includeDeprecated: false) { name }
              allFields: fields(includeDeprecated: true) {
                name
                isDeprecated
                deprecationReason
                activeArgs: args(includeDeprecated: false) { name }
                allArgs: args(includeDeprecated: true) { name isDeprecated deprecationReason }
              }
            }
          }
        QUERY

        data = response.fetch("data")

        filter_input = data.fetch("filterInput")
        expect(filter_input.fetch("activeInputFields").map { |f| f.fetch("name") }).not_to include("old_label")
        input_fields_by_name = filter_input.fetch("allInputFields").to_h { |f| [f.fetch("name"), f] }
        expect(input_fields_by_name.fetch("old_label")).to eq({
          "name" => "old_label",
          "isDeprecated" => true,
          "deprecationReason" => "Filter by id instead"
        })
        expect(input_fields_by_name.fetch("id")).to eq({
          "name" => "id",
          "isDeprecated" => false,
          "deprecationReason" => nil
        })

        expect(data.fetch("status")).to eq({
          "activeValues" => [{"name" => "ACTIVE"}],
          "allValues" => [
            {"name" => "ACTIVE", "isDeprecated" => false, "deprecationReason" => nil},
            {"name" => "LEGACY", "isDeprecated" => true, "deprecationReason" => "Use ACTIVE"}
          ]
        })

        item_data = data.fetch("item")
        expect(item_data.fetch("activeFields").map { |f| f.fetch("name") }).not_to include("old_label")

        fields_by_name = item_data.fetch("allFields").to_h { |f| [f.fetch("name"), f] }
        expect(fields_by_name.fetch("old_label")).to include(
          "isDeprecated" => true,
          "deprecationReason" => "Use id"
        )
        expect(fields_by_name.fetch("lookup")).to include(
          "activeArgs" => [{"name" => "active_arg"}],
          "allArgs" => contain_exactly(
            {"name" => "active_arg", "isDeprecated" => false, "deprecationReason" => nil},
            {"name" => "legacy_arg", "isDeprecated" => true, "deprecationReason" => "No longer supported"}
          )
        )
      end
    end
  end
end
