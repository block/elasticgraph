# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/constants"
require "elastic_graph/elasticsearch/client"
require "elastic_graph/graphql/datastore_query"
require "elastic_graph/graphql/datastore_search_router"
require "elastic_graph/graphql/datastore_response/search_response"
require "elastic_graph/support/monotonic_clock"
require "support/sort"

module ElasticGraph
  class GraphQL
    RSpec.describe DatastoreSearchRouter, :capture_logs do
      include SortSupport

      attr_accessor :schema_artifacts

      before(:context) do
        self.schema_artifacts = generate_schema_artifacts do |schema|
          schema.object_type "Widget" do |t|
            t.field "id", "ID!"
            t.field "created_at", "DateTime"
            t.field "currency", "String"
            t.field "name", "String"
            t.field "some_field", "String!"
            t.index "widgets" do |i|
              i.rollover :yearly, "created_at"
            end
          end

          schema.object_type "Gadget" do |t|
            t.field "id", "ID!"
            t.field "created_at", "DateTime"
            t.index "gadgets" do |i|
              i.rollover :yearly, "created_at"
            end
          end

          schema.object_type "NonRolloverWidget" do |t|
            t.field "id", "ID!"
            t.index "non_rollover_widgets"
          end
        end
      end

      let(:empty_response) do
        DatastoreResponse::SearchResponse::RAW_EMPTY.merge(
          "took" => 5, "_shards" => {"total" => 3, "successful" => 1, "skipped" => 0, "failed" => 0}, "status" => 200
        )
      end

      let(:no_shards_searched_response) do
        DatastoreResponse::SearchResponse::RAW_EMPTY.merge(
          "took" => 5, "_shards" => {"total" => 0, "successful" => 0, "skipped" => 0, "failed" => 0}, "status" => 200
        )
      end

      let(:main_datastore_client) { instance_spy(Elasticsearch::Client, cluster_name: "main", list_indices_matching: ["widgets_rollover__2024", "widgets_rollover__2025"]) }
      let(:other_datastore_client) { instance_spy(Elasticsearch::Client, cluster_name: "other") }
      let(:graphql) { build_graphql }
      let(:router) { graphql.datastore_search_router }
      let(:datastore_query_builder) { graphql.datastore_query_builder }
      let(:now_when_msearch_is_called) { 100_000 }
      let(:monotonic_clock) { instance_double(Support::MonotonicClock, now_in_ms: now_when_msearch_is_called) }

      describe "#msearch" do
        before do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            empty_response.merge("r" => 1),
            empty_response.merge("r" => 2),
            empty_response.merge("r" => 3)
          ])
        end

        let(:sort_list) { [{"foo" => {"order" => "asc"}}] }
        let(:query1) { new_widgets_query(default_page_size: 10, individual_docs_needed: true) }
        let(:query2) { new_widgets_query(default_page_size: 3, individual_docs_needed: true) }

        it "passes index options along with each search body to the datastore" do
          router.msearch([query1, query2])

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(body: [
            {index: "widgets_rollover__*", ignore_unavailable: true},
            a_hash_including(sort: sort_list_with_missing_option_for(sort_list), size: a_value_within(1).of(10)),
            {index: "widgets_rollover__*", ignore_unavailable: true},
            a_hash_including(sort: sort_list_with_missing_option_for(sort_list), size: a_value_within(1).of(3))
          ]))
        end

        it "performs the request with a client-side timeout configured from the query deadlines" do
          router.msearch([query1.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 117)])

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(headers: {
            TIMEOUT_MS_HEADER => "117",
            OPAQUE_ID_HEADER => "elasticgraph-graphql"
          }))
        end

        it "passes no timeout when no queries have a deadline" do
          expect(query1.monotonic_clock_deadline).to be nil
          expect(query2.monotonic_clock_deadline).to be nil

          router.msearch([query1, query2])
          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(headers: {
            OPAQUE_ID_HEADER => "elasticgraph-graphql"
          }))
        end

        it "picks the numerical (not lexicographical) minimum timeout when multiple queries have a deadline" do
          router.msearch([
            query1.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 117),
            query2.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 9)
          ])

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(headers: {
            TIMEOUT_MS_HEADER => "9",
            OPAQUE_ID_HEADER => "elasticgraph-graphql"
          }))
        end

        it "ignores queries that have no `monotonic_clock_deadline` when picking the overall timeout" do
          router.msearch([
            query1.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 117),
            query1.merge_with(monotonic_clock_deadline: nil),
            query2.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 9)
          ])

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(headers: {
            TIMEOUT_MS_HEADER => "9",
            OPAQUE_ID_HEADER => "elasticgraph-graphql"
          }))
        end

        it "allows callers to provide opaque id parts for the datastore request" do
          router.msearch([query1], opaque_id_parts: ["elasticgraph-graphql", "client=client-name", "query=GetColors/abc123"])

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(headers: {
            OPAQUE_ID_HEADER => "elasticgraph-graphql;client=client-name;query=GetColors/abc123"
          }))
        end

        it "omits the opaque id header when the provided parts normalize to an empty value" do
          router.msearch([query1], opaque_id_parts: [nil, " ", ""])

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(headers: {}))
        end

        it "avoids sending an identical query multiple times in the same HTTP request" do
          allow(main_datastore_client).to receive(:msearch) do |queries|
            # We use `each_slice(2)` because each query has two parts (a `header` and a `body`).
            expect(queries.fetch(:body).each_slice(2).size).to eq 2
            {
              "took" => 10,
              "responses" => [
                empty_response.merge("r" => 1),
                empty_response.merge("r" => 2)
              ]
            }
          end

          query_tracker = QueryDetailsTracker.empty

          # Here we are creating a different `DatastoreQuery` object (by assigning a different deadline) but the query payload is identical.
          query3 = query1.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 10000)
          responses = router.msearch([query1, query2, query3], query_tracker: query_tracker)

          expect(responses.size).to eq(3)
          expect(responses.fetch(query3)).to eq(responses.fetch(query1))
          expect(responses.fetch(query2)).not_to eq(responses.fetch(query1))

          expect(query_tracker.query_counts_per_datastore_request).to eq [2]
        end

        it "raises `Errors::RequestExceededDeadlineError` if a query has a deadline in the past" do
          queries = [
            query1.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + -3),
            query2.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 9)
          ]

          expect {
            router.msearch(queries)
          }.to raise_error Errors::RequestExceededDeadlineError, /already \d+ ms past/
        end

        it "raises `Errors::RequestExceededDeadlineError` if a query has a deadline at the exact current monotonic clock time" do
          queries = [
            query1.merge_with(monotonic_clock_deadline: now_when_msearch_is_called),
            query2.merge_with(monotonic_clock_deadline: now_when_msearch_is_called + 9)
          ]

          expect {
            router.msearch(queries)
          }.to raise_error Errors::RequestExceededDeadlineError, /already \d+ ms past/
        end

        it "returns an `DatastoreResponse::SearchResponse` for each response from the datastore in a hash" do
          responses = router.msearch([query1, query2])

          expect(responses.values).to all be_a DatastoreResponse::SearchResponse
          expect(responses.keys).to eq [query1, query2]
          expect(responses.values.map(&:metadata)).to match [
            a_hash_including("r" => 1),
            a_hash_including("r" => 2)
          ]
        end

        it "raises `Errors::SearchFailedError` if a search fails for a transient reason" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            empty_response,
            {"took" => 5, "error" => {"bad stuff" => "happened"}, "status" => 400}
          ])

          expect {
            router.msearch([query1, query2])
          }.to raise_error(Errors::SearchFailedError, a_string_including(
            "2) ", '{"index":"widgets_rollover__*","ignore_unavailable":true}', '{"bad stuff" => "happened"}'
          ).and(excluding(
            # These are parts of the body of the request, which we don't want included because it could contain PII!
            "track_total_hits", "size",
            # The error should not contain a stray double quote dangling after the inspected error hash.
            '{"bad stuff" => "happened"}"'
          )))
        end

        it "raises `::GraphQL::ExecutionError` if a search fails for a non-transient `too_many_buckets_exception` reason" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            empty_response,
            {
              "status" => 400,
              "error" => {
                "root_cause" => [],
                "type" => "search_phase_execution_exception",
                "reason" => "",
                "grouped" => true,
                "caused_by" => {
                  "type" => "too_many_buckets_exception",
                  "reason" => "Trying to create too many buckets. Must be less than or equal to: [65535] but was [2056004]. This limit can be set by changing the [search.max_buckets] cluster level setting.",
                  "max_buckets" => 65535
                }
              }
            }
          ])

          expect {
            router.msearch([query1, query2])
          }.to raise_error ::GraphQL::ExecutionError, a_string_including(
            "Aggregation query produces too many groupings. Reduce the grouping cardinality to less than 65535 and try again."
          )
        end

        it "raises `::GraphQL::ExecutionError` if a search queries no shards from an unconfigured rollover index" do
          allow(main_datastore_client).to receive(:list_indices_matching).with("widgets_rollover__*").and_return([])
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            empty_response,
            no_shards_searched_response
          ])

          expect {
            router.msearch([query1, query2])
          }.to raise_error ::GraphQL::ExecutionError, a_string_including(
            "The datastore indices have not been configured. They must be configured before ElasticGraph can serve queries."
          )
        end

        it "raises `::GraphQL::ExecutionError` if a search queries no shards from an unconfigured non-rollover index" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            no_shards_searched_response
          ])

          expect {
            router.msearch([new_non_rollover_widgets_query])
          }.to raise_error ::GraphQL::ExecutionError, a_string_including(
            "The datastore indices have not been configured. They must be configured before ElasticGraph can serve queries."
          )
        end

        it "ignores index definitions excluded by a `__typename` filter when no shards are searched" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            no_shards_searched_response
          ])

          widgets_def = graphql.datastore_core.index_definitions_by_name.fetch("widgets")
          non_rollover_widgets_def = graphql.datastore_core.index_definitions_by_name.fetch("non_rollover_widgets")
          narrowed_query = datastore_query_builder.new_query(
            initial_search_index_definitions: [widgets_def, non_rollover_widgets_def],
            client_filters: [{"__typename" => {"equal_to_any_of" => ["Widget"]}}],
            requested_fields: ["id"]
          )
          expect(narrowed_query.search_index_expression.to_s).to eq("widgets_rollover__*")

          expect {
            expect(router.msearch([narrowed_query]).fetch(narrowed_query).documents).to eq([])
          }.to log_warning(a_string_including("widgets_rollover__*").and(excluding("non_rollover_widgets")))
        end

        it "raises `::GraphQL::ExecutionError` if a search of a rollover index and an unconfigured non-rollover index queries no shards" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            no_shards_searched_response
          ])

          widgets_def = graphql.datastore_core.index_definitions_by_name.fetch("widgets")
          non_rollover_widgets_def = graphql.datastore_core.index_definitions_by_name.fetch("non_rollover_widgets")
          query = datastore_query_builder.new_query(
            initial_search_index_definitions: [widgets_def, non_rollover_widgets_def],
            requested_fields: ["id"]
          )
          expect(query.search_index_expression.to_s).to eq("non_rollover_widgets,widgets_rollover__*")

          expect {
            router.msearch([query])
          }.to raise_error ::GraphQL::ExecutionError, a_string_including(
            "The datastore indices have not been configured. They must be configured before ElasticGraph can serve queries."
          )
        end

        it "returns no results if no shards are searched after all cached rollover indices are deleted" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            no_shards_searched_response
          ])

          expect(query1.search_index_expression.to_s).to eq("widgets_rollover__*")

          expect {
            expect(router.msearch([query1]).fetch(query1).documents).to eq([])
          }.to log_warning(a_string_including("No shards", "widgets_rollover__*", "main", "cached rollover indices"))
        end

        it "returns no results if a search that excludes a cached rollover index queries no shards" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            empty_response,
            no_shards_searched_response
          ])

          query_excluding_indices = query2.merge_with(client_filters: [{"created_at" => {"gte" => "2025-01-01T00:00:00Z"}}])
          expect(query_excluding_indices.search_index_expression.to_s).to eq("widgets_rollover__*,-widgets_rollover__2024")

          expect {
            responses_by_query = router.msearch([query1, query_excluding_indices])
            expect(responses_by_query.values.map(&:documents)).to eq [[], []]
          }.to log_warning(a_string_including(query_excluding_indices.search_index_expression.to_s))

          expect(main_datastore_client).to have_received(:msearch).with(a_hash_including(body: [
            {index: "widgets_rollover__*", ignore_unavailable: true},
            anything,
            {index: "widgets_rollover__*,-widgets_rollover__2024", ignore_unavailable: true},
            anything
          ]))
        end

        it "returns no results without warning when the filter excludes every cached index" do
          allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [
            no_shards_searched_response
          ])

          query = query1.merge_with(client_filters: [{"created_at" => {"gte" => "2026-01-01T00:00:00Z"}}])
          expect(query.search_index_expression.to_s).to eq("widgets_rollover__*,-widgets_rollover__2024,-widgets_rollover__2025")

          expect {
            expect(router.msearch([query]).fetch(query).documents).to eq([])
          }.to avoid_logging_warnings
        end

        context "when the filter excludes every cached index of only one of two rollover index definitions" do
          before do
            allow(main_datastore_client).to receive(:list_indices_matching).with("gadgets_rollover__*").and_return(["gadgets_rollover__2026"])
            allow(main_datastore_client).to receive(:msearch).and_return("took" => 10, "responses" => [no_shards_searched_response])
          end

          it "warns when both definitions are searched" do
            expect {
              router.msearch([new_widgets_and_gadgets_query])
            }.to log_warning(a_string_including("gadgets_rollover__*"))
          end

          it "does not warn when a `__typename` filter narrows the search to the fully excluded definition" do
            expect {
              router.msearch([new_widgets_and_gadgets_query({"__typename" => {"equal_to_any_of" => ["Widget"]}})])
            }.to avoid_logging_warnings
          end

          def new_widgets_and_gadgets_query(*filters)
            datastore_query_builder.new_query(
              initial_search_index_definitions: graphql.datastore_core.index_definitions_by_name.fetch_values("widgets", "gadgets"),
              client_filters: [{"created_at" => {"gte" => "2026-01-01T00:00:00Z"}}, *filters],
              requested_fields: ["id"]
            )
          end
        end

        it "logs warning if a query has failed shards" do
          shard_failure_bits = {
            "_shards" => {
              "total" => 640,
              "successful" => 620,
              "skipped" => 0,
              "failed" => 20,
              "failures" => [
                {
                  "shard" => 15,
                  "index" => "widgets",
                  "node" => "uMUNaPy6TBa6j9fzRFpv0w",
                  "reason" => {
                    "type" => "illegal_argument_exception",
                    "reason" => "numHits must be > 0; TotalHitCountCollector can be used for the total hit count"
                  }
                }
              ]
            }
          }

          allow(main_datastore_client).to receive(:msearch).and_return("took" => 12, "responses" => [
            empty_response,
            empty_response.merge(shard_failure_bits)
          ])

          expect {
            router.msearch([query1, query2])
          }.to log(a_string_including(
            "The following queries have failed shards",
            "Query 2",
            "against index `widgets_rollover__*`",
            "illegal_argument_exception",
            "numHits must be > 0; TotalHitCountCollector can be used for the total hit count"
          ))
        end

        it "avoids the I/O cost of querying the datastore when given an empty list of queries" do
          results = router.msearch([])

          expect(results).to eq({})
          expect(main_datastore_client).not_to have_received(:msearch)
        end

        it "does not assume `Query.perform` yields all queries" do
          empty_query = new_widgets_query(requested_fields: [], total_document_count_needed: false)
          expect(empty_query).to be_empty

          results = router.msearch([query1, empty_query])
          expect(results.size).to eq(2)
        end

        it "records how long the queries took from the client and server's perspective" do
          allow(main_datastore_client).to receive(:msearch).and_return(
            {"took" => 47, "responses" => [empty_response.merge("r" => 1)]},
            {"took" => 12, "responses" => [empty_response.merge("r" => 2)]}
          )

          allow(monotonic_clock).to receive(:now_in_ms).and_return(100, 340, 500, 530)
          query_tracker = QueryDetailsTracker.empty

          expect {
            router.msearch([query1], query_tracker: query_tracker)
          }.to change { query_tracker.datastore_query_server_duration_ms }.from(0).to(47)
            .and change { query_tracker.datastore_query_client_duration_ms }.from(0).to(240)

          expect {
            router.msearch([query2], query_tracker: query_tracker)
          }.to change { query_tracker.datastore_query_server_duration_ms }.from(47).to(59)
            .and change { query_tracker.datastore_query_client_duration_ms }.from(240).to(270)
        end

        it "records how many shards were queried" do
          allow(main_datastore_client).to receive(:msearch).and_return(
            {
              "took" => 47, "responses" => [
                Support::HashUtil.deep_merge(empty_response, {"_shards" => {"total" => 7}}),
                Support::HashUtil.deep_merge(empty_response, {"_shards" => {"total" => 12}})
              ]
            },
            {
              "took" => 12, "responses" => [
                Support::HashUtil.deep_merge(empty_response, {"_shards" => {"total" => 200}})
              ]
            }
          )

          query_tracker = QueryDetailsTracker.empty

          expect {
            router.msearch([query1, query2], query_tracker: query_tracker)
          }.to change { query_tracker.queried_shard_count }.from(0).to(19)

          expect {
            router.msearch([query2], query_tracker: query_tracker)
          }.to change { query_tracker.queried_shard_count }.from(19).to(219)
        end

        it "tolerates the datastore server response not indicating how long it took" do
          allow(main_datastore_client).to receive(:msearch).and_return("responses" => [
            empty_response.merge("r" => 1)
          ])

          query_tracker = QueryDetailsTracker.empty

          expect {
            router.msearch([query1], query_tracker: query_tracker)
          }.not_to change { query_tracker.datastore_query_server_duration_ms }.from(0)
        end

        it "prints via `puts` the datastore query and response only when `DEBUG_QUERY` is set" do
          formatted_messages_pattern = /QUERY:\n.*"index": "widgets_rollover__\*".*\nRESPONSE:\n.*"responses"/m
          with_env("DEBUG_QUERY" => "1") do
            expect {
              router.msearch([query1, query2])
            }.to output(formatted_messages_pattern).to_stdout
          end

          with_env("DEBUG_QUERY" => nil) do
            expect {
              router.msearch([query1, query2])
            }.not_to output(formatted_messages_pattern).to_stdout
          end
        end

        def new_widgets_query(default_page_size: 50, **args)
          options = {
            initial_search_index_definitions: [graphql.datastore_core.index_definitions_by_name.fetch("widgets")],
            sort: sort_list
          }.merge(args)

          datastore_query_builder.with(default_page_size: default_page_size).new_query(**options)
        end

        def new_non_rollover_widgets_query
          datastore_query_builder.new_query(
            initial_search_index_definitions: [graphql.datastore_core.index_definitions_by_name.fetch("non_rollover_widgets")],
            requested_fields: ["id"]
          )
        end
      end

      def build_graphql
        super(clients_by_name: {"main" => main_datastore_client, "other" => other_datastore_client}, monotonic_clock: monotonic_clock, schema_artifacts: schema_artifacts)
      end
    end
  end
end
