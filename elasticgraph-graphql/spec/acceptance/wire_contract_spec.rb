# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/graphql"
require "elastic_graph/indexer"
require "fileutils"
require "yaml"
require_relative "elasticgraph_graphql_acceptance_support"

module ElasticGraph
  RSpec.describe "ElasticGraph::GraphQL--wire contract" do
    include_context "ElasticGraph GraphQL acceptance support"

    with_both_casing_forms do
      let(:equal_to_any_of) { case_correctly("equal_to_any_of") }
      let(:workspace_id) { case_correctly("workspace_id") }
      let(:created_at) { case_correctly("created_at") }

      describe "structured query duration log contract" do
        it "logs query_fingerprint, unique_shard_routing_values, and unique_search_index_expressions", :expect_search_routing, :expect_index_exclusions do
          index_records(
            build(:widget, id: "w-wire-1", workspace_id: "ws-wire-1", created_at: "2020-06-15T12:00:00Z")
          )

          query_string = <<~QUERY
            query WidgetWireLog {
              widgets(filter: {
                #{workspace_id}: { #{equal_to_any_of}: ["ws-wire-1"] }
                #{created_at}: { gte: "2020-01-01T00:00:00Z", lt: "2021-01-01T00:00:00Z" }
              }) {
                nodes { id }
              }
            }
          QUERY

          response = call_graphql_query(query_string)
          expect(response.fetch("data").fetch("widgets").fetch("nodes")).to eq([{"id" => "w-wire-1"}])

          duration_log = logged_jsons_of_type("ElasticGraphQueryExecutorQueryDuration").last
          rollover_prefix = "#{index_definition_name_for("widgets")}_rollover"
          expected_index_expression = [
            "#{rollover_prefix}__*",
            "-#{rollover_prefix}__2019",
            "-#{rollover_prefix}__2021",
            "-#{rollover_prefix}__after_2021",
            "-#{rollover_prefix}__before_2019"
          ].join(",")

          expect(duration_log).to include(
            "message_type" => "ElasticGraphQueryExecutorQueryDuration",
            "query_name" => "WidgetWireLog",
            "query_fingerprint" => a_string_matching(%r{\AWidgetWireLog/\S+/\d+/\S+\z}),
            "unique_shard_routing_values" => "ws-wire-1",
            "unique_shard_routing_value_count" => 1,
            "unique_search_index_expressions" => expected_index_expression,
            "datastore_request_count" => 1,
            "datastore_query_count" => 1,
            "over_slow_threshold" => "false"
          )
        end
      end

      describe "Untyped numeric edge cases" do
        it "indexes and filters Untyped scientific floats (1e-7, 1e15) and >64-bit integers via equal_to_any_of" do
          numeric_cases = {
            "w-small-float" => 1e-7,
            "w-large-float" => 1e15,
            "w-huge-pos-int" => 10**20,
            "w-huge-neg-int" => -(10**20)
          }

          index_records(
            *numeric_cases.map { |id, value| build(:widget, id: id, metadata: value) }
          )

          query_string = <<~QUERY
            query($value: Untyped) {
              widgets(filter: { metadata: { #{equal_to_any_of}: [$value] } }) {
                nodes {
                  id
                  metadata
                }
              }
            }
          QUERY

          numeric_cases.each do |id, value|
            response = call_graphql_query(query_string, variables: {"value" => value})
            expect(response.fetch("data").fetch("widgets").fetch("nodes")).to eq([
              {"id" => id, "metadata" => value}
            ])
          end
        end
      end
    end

    describe "booting from a real config/settings YAML file with datastore nesting", :in_temp_dir do
      it "boots Indexer and GraphQL from YAML, honors datastore and graphql settings, and serves indexed data" do
        ::FileUtils.mkdir_p(["config/settings", "log"])
        parsed_test_settings = CommonSpecHelpers.parsed_test_settings_yaml
        main_cluster = parsed_test_settings.dig("datastore", "clusters", "main")
        artifacts_dir = ::File.expand_path(
          parsed_test_settings.dig("schema_artifacts", "directory"),
          CommonSpecHelpers::REPO_ROOT
        )

        settings_yaml = {
          "datastore" => {
            "client_faraday_adapter" => {
              "name" => "httpx",
              "require" => "httpx/adapters/faraday"
            },
            "clusters" => {
              "main" => {
                "url" => main_cluster.fetch("url"),
                "backend" => datastore_backend.to_s,
                "settings" => {}
              }
            },
            "index_definitions" => parsed_test_settings.dig("datastore", "index_definitions")
          },
          "graphql" => {
            "default_page_size" => 2,
            "max_page_size" => 5
          },
          "indexer" => {
            "latency_slo_thresholds_by_timestamp_in_ms" => {}
          },
          "logger" => {
            "device" => "log/boot_test.log"
          },
          "schema_artifacts" => {
            "directory" => artifacts_dir
          }
        }

        settings_path = "config/settings/local.yaml"
        ::File.write(settings_path, ::YAML.dump(settings_yaml))

        booted_indexer = Indexer.from_yaml_file(settings_path)
        booted_graphql = GraphQL.from_yaml_file(settings_path)

        events = [1, 2, 3].map { |n| build_upsert_event(:component, id: "yaml-c#{n}", name: "YAML Component #{n}") }
        booted_indexer.processor.process(events, refresh_indices: true)

        default_page = booted_graphql.graphql_query_executor.execute(<<~QUERY)
          query {
            components(order_by: [id_ASC]) {
              nodes { id name }
            }
          }
        QUERY
        expect(default_page["errors"]).to be nil
        expect(default_page.fetch("data").fetch("components").fetch("nodes")).to eq([
          {"id" => "yaml-c1", "name" => "YAML Component 1"},
          {"id" => "yaml-c2", "name" => "YAML Component 2"}
        ])

        full_page = booted_graphql.graphql_query_executor.execute(<<~QUERY)
          query {
            components(first: 5, order_by: [id_ASC]) {
              nodes { id }
            }
          }
        QUERY
        expect(full_page["errors"]).to be nil
        expect(full_page.fetch("data").fetch("components").fetch("nodes")).to eq([
          {"id" => "yaml-c1"},
          {"id" => "yaml-c2"},
          {"id" => "yaml-c3"}
        ])
      end
    end
  end
end
