# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/elasticsearch/client"
require "elastic_graph/graphql/client"
require "elastic_graph/query_registry/graphql_extension"
require "elastic_graph/query_registry/registration_status"
require "elastic_graph/support/hash_util"
require "fileutils"
require "graphql"
require "yaml"

module ElasticGraph
  RSpec.describe "QueryRegistry", :capture_logs, :in_temp_dir do
    let(:query_registry_dir) { "query_registry" }

    let(:widget_name_string) do
      <<~EOS.strip
        query WidgetName {
          __type(name: "Widget") {
            name
          }
        }
      EOS
    end

    let(:part_name_string) do
      <<~EOS.strip
        query PartName {
          __type(name: "Part") {
            name
          }
        }
      EOS
    end

    it "responds to unregistered queries with a clear error while allowing registered queries, logging appropriate registration status" do
      register_query "client1", "WidgetName", widget_name_string
      register_query "client2", "PartName", part_name_string

      differing_widget_name_string = <<~EOS.strip
        query WidgetName {
          __type(name: "Widget") {
            name
            description
          }
        }
      EOS

      query_executor = build_query_executor_with_registry_options(
        allow_unregistered_clients: false,
        allow_any_query_for_clients: ["adhoc_client", "client1"],
        path_to_registry: query_registry_dir
      )

      expect(execute(query_executor, widget_name_string, on_behalf_of: "client1")).to eq("data" => {"__type" => {"name" => "Widget"}})
      expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::MATCHED_REGISTERED_QUERY)

      expect(execute(query_executor, part_name_string, on_behalf_of: "client2")).to eq("data" => {"__type" => {"name" => "Part"}})
      expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::MATCHED_REGISTERED_QUERY)

      expect(execute(query_executor, part_name_string, on_behalf_of: "adhoc_client")).to eq("data" => {"__type" => {"name" => "Part"}})
      expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::UNREGISTERED_CLIENT)

      expect(execute(query_executor, differing_widget_name_string, on_behalf_of: "client1")).to include("data" => hash_including("__type" => hash_including("name" => "Widget")))
      expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::DIFFERING_REGISTERED_QUERY)

      expect {
        expect(execute(query_executor, widget_name_string, on_behalf_of: "client2")).to match("errors" => [
          {"message" => a_string_including("Query WidgetName", "is unregistered", "client2")}
        ])
        expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::UNREGISTERED_QUERY)

        expect(execute(query_executor, part_name_string, on_behalf_of: "client1")).to eq("data" => {"__type" => {"name" => "Part"}})
        expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::UNREGISTERED_QUERY)

        expect(execute(query_executor, part_name_string, on_behalf_of: "client3")).to match("errors" => [
          {"message" => a_string_including("client3", "is not a registered client")}
        ])
        expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::UNREGISTERED_CLIENT)
      }.to log_warning a_string_including("is unregistered")
    end

    it "allows the ElasticGraph eager-loading query to proceed even with restrictive options" do
      register_query "client1", "WidgetName", widget_name_string

      graphql = build_graphql_with_registry_options(
        allow_unregistered_clients: false,
        allow_any_query_for_clients: [],
        path_to_registry: query_registry_dir
      )

      executed_query_strings = track_executed_query_strings
      graphql.load_dependencies_eagerly
      expect(executed_query_strings).to eq [GraphQL::EAGER_LOAD_QUERY]
    end

    it "does nothing when loaded but not configured" do
      query_executor = build_query_executor_with_registry_options

      expect(execute(query_executor, widget_name_string, on_behalf_of: "client1")).to eq("data" => {"__type" => {"name" => "Widget"}})
      expect(execute(query_executor, widget_name_string, on_behalf_of: "client2")).to eq("data" => {"__type" => {"name" => "Widget"}})
      expect(execute(query_executor, part_name_string, on_behalf_of: "client2")).to eq("data" => {"__type" => {"name" => "Part"}})
      expect(execute(query_executor, part_name_string, on_behalf_of: "adhoc_client")).to eq("data" => {"__type" => {"name" => "Part"}})
    end

    it "handles a request that has no query" do
      register_query "client1", "WidgetName", widget_name_string

      query_executor = build_query_executor_with_registry_options(
        allow_unregistered_clients: false,
        allow_any_query_for_clients: [],
        path_to_registry: query_registry_dir
      )

      expect {
        expect(execute(query_executor, nil, on_behalf_of: "client1")).to match("errors" => [
          {"message" => a_string_including("Query (no query string) is unregistered", "client1")}
        ])
      }.to log_warning a_string_including("is unregistered")
    end

    it "canonicalizes registered queries across `@eg_latency_slo`, variable order, and formatting while preserving semantic differences" do
      registered_query = <<~GRAPHQL.strip
        query TypeLookup($first: String!, $second: String! = "Part") @eg_latency_slo(ms: 2000) {
          firstType: __type(name: $first) {
            ...TypeFields
          }
          secondType: __type(name: $second) {
            ...TypeFields
          }
        }

        fragment TypeFields on __Type {
          name
        }
      GRAPHQL

      register_query "client1", "TypeLookup", registered_query

      query_executor = build_query_executor_with_registry_options(
        allow_unregistered_clients: false,
        allow_any_query_for_clients: [],
        path_to_registry: query_registry_dir
      )

      # Reordered variable declarations, changed/omitted operation-level `@eg_latency_slo`,
      # extra comments, commas, and whitespace all match the registered query.
      equivalent_query = <<~GRAPHQL
        # Leading comment
        query TypeLookup(
          $second: String! = "Part",
          $first: String!,
        ) @eg_latency_slo(ms: 5000) {
          firstType: __type(name: $first) { ...TypeFields },
          secondType: __type(name: $second) {
            # inline comment
            ...TypeFields
          }
        }
        fragment TypeFields on __Type { name }
      GRAPHQL

      expect(execute(query_executor, equivalent_query, on_behalf_of: "client1", variables: {"first" => "Widget"})).to eq(
        "data" => {"firstType" => {"name" => "Widget"}, "secondType" => {"name" => "Part"}}
      )
      expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::MATCHED_REGISTERED_QUERY)

      without_slo_query = registered_query.sub(" @eg_latency_slo(ms: 2000)", "")
      expect(execute(query_executor, without_slo_query, on_behalf_of: "client1", variables: {"first" => "Widget"})).to eq(
        "data" => {"firstType" => {"name" => "Widget"}, "secondType" => {"name" => "Part"}}
      )
      expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::MATCHED_REGISTERED_QUERY)

      # Non-operation directives (on fragments or fields) are preserved and must not be stripped.
      slo_on_fragment_query = registered_query.sub("fragment TypeFields on __Type", "fragment TypeFields on __Type @eg_latency_slo(ms: 2000)")
      field_directive_query = registered_query.sub("...TypeFields", "...TypeFields @include(if: true)")

      # Changing or removing a variable default is a semantic difference and must not match.
      omitted_default_query = registered_query.sub('$second: String! = "Part"', "$second: String!")

      [slo_on_fragment_query, field_directive_query, omitted_default_query].each do |non_matching_query|
        expect {
          expect(execute(query_executor, non_matching_query, on_behalf_of: "client1", variables: {"first" => "Widget"})).to match("errors" => [
            {"message" => a_string_including("differs from the registered form of `TypeLookup`", "client1")}
          ])
        }.to log_warning a_string_including("differs from the registered form")
        expect(logged_duration_messages.last).to include("query_registration_status" => QueryRegistry::RegistrationStatus::DIFFERING_REGISTERED_QUERY)
      end
    end

    it "distinguishes an explicit `= null` variable default from an omitted default during canonicalization" do
      register_query "client1", "NullDefaultLookup", <<~GRAPHQL.strip
        query NullDefaultLookup($includeDeprecated: Boolean = null) {
          __type(name: "Widget") {
            fields(includeDeprecated: $includeDeprecated) {
              name
            }
          }
        }
      GRAPHQL

      query_executor = build_query_executor_with_registry_options(
        allow_unregistered_clients: false,
        allow_any_query_for_clients: [],
        path_to_registry: query_registry_dir
      )

      omitted_null_default_query = <<~GRAPHQL.strip
        query NullDefaultLookup($includeDeprecated: Boolean) {
          __type(name: "Widget") {
            fields(includeDeprecated: $includeDeprecated) {
              name
            }
          }
        }
      GRAPHQL

      expect {
        expect(execute(query_executor, omitted_null_default_query, on_behalf_of: "client1")).to match("errors" => [
          {"message" => a_string_including("differs from the registered form of `NullDefaultLookup`", "client1")}
        ])
      }.to log_warning a_string_including("differs from the registered form")
    end

    it "rejects queries with duplicate input field names" do
      register_query "client1", "WidgetName", widget_name_string

      duplicate_input_query = <<~GRAPHQL.strip
        query DuplicateInputFields {
          widgets(filter: { name: { equal_to_any_of: ["a"] }, name: { equal_to_any_of: ["b"] } }) {
            nodes {
              id
            }
          }
        }
      GRAPHQL

      query_executor = build_query_executor_with_registry_options(
        allow_unregistered_clients: true,
        allow_any_query_for_clients: ["client1"],
        path_to_registry: query_registry_dir
      )

      result = nil
      expect {
        result = execute(query_executor, duplicate_input_query, on_behalf_of: "client1")
      }.to log_warning(a_string_including('There can be only one input field named \"name\"'))

      expect(result).not_to have_key("data")
      expect(result.fetch("errors")).to include(
        a_hash_including("message" => 'There can be only one input field named "name"')
      )
    end

    def build_query_executor_with_registry_options(**options)
      build_graphql_with_registry_options(**options).graphql_query_executor
    end

    def build_graphql_with_registry_options(**options)
      extension_settings =
        if options.empty?
          {}
        else
          {"query_registry" => Support::HashUtil.stringify_keys(options)}
        end

      build_graphql(
        extension_settings: extension_settings,
        extension_modules: [QueryRegistry::GraphQLExtension],
        client_faraday_adapter: DatastoreCore::Configuration::ClientFaradayAdapter.new(
          name: :test,
          require: nil
        )
      )
    end

    def execute(query_executor, query_string, on_behalf_of:, variables: {})
      query_executor.execute(
        query_string,
        variables: variables,
        client: GraphQL::Client.new(name: on_behalf_of, source_description: "some-description")
      ).to_h
    end

    def register_query(client_name, query_name, query_string)
      query_dir = File.join(query_registry_dir, client_name)
      FileUtils.mkdir_p(query_dir)

      full_file_name = File.join(query_dir, query_name) + ".graphql"
      File.write(full_file_name, query_string)
    end

    def track_executed_query_strings
      executed_query_strings = []

      allow(::GraphQL::Execution::Interpreter).to receive(:run_all).and_wrap_original do |original, schema, queries, **options|
        executed_query_strings.concat(queries.map(&:query_string))
        original.call(schema, queries, **options)
      end

      executed_query_strings
    end

    def logged_duration_messages
      logged_jsons_of_type("ElasticGraphQueryExecutorQueryDuration")
    end
  end
end
