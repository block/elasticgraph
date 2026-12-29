# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/indexer"
require "elastic_graph/indexer/event"
require "elastic_graph/indexer/ingestion_adapter"
require "elastic_graph/indexer/record_preparer"
require "elastic_graph/schema_artifacts/runtime_metadata/scalar_type"
require "elastic_graph/schema_definition/api"

module ElasticGraph
  RSpec.describe "ElasticGraph::Indexer--wire contract", :factories, :capture_logs do
    for_each_ingestion_format do |format|
      describe "post-_bulk latency clock capture and structured log keys" do
        it "captures the latency clock after _bulk completes and logs all ElasticGraphIndexingLatencies keys" do
          current_time = ::Time.utc(2020, 6, 1, 12, 0, 0)
          advancing_clock = instance_double(::Time.singleton_class)
          allow(advancing_clock).to receive(:now) { current_time }

          indexer_with_clock = build_indexer(
            clock: advancing_clock,
            latency_slo_thresholds_by_timestamp_in_ms: {"originated_at" => 500}
          )

          client = indexer_with_clock.datastore_core.clients_by_name.fetch("main")
          allow(client).to receive(:bulk).and_wrap_original do |original_bulk, **kwargs|
            # Simulate a 750ms _bulk call: pre-_bulk latency is 100ms (good), post-_bulk is 850ms (bad).
            current_time += 0.75
            original_bulk.call(**kwargs)
          end

          originated_at = "2020-06-01T11:59:59.900Z"
          event = build_upsert_event(:component, id: "c-lat", name: "Latency Test", __version: 1).with(
            message_id: "msg-bulk-latency",
            latency_timestamps: {"originated_at" => originated_at}
          )

          process_indexing_events([event], via: indexer_with_clock)

          latency_logs = logged_jsons_of_type("ElasticGraphIndexingLatencies")
          expect(latency_logs).to eq([
            {
              "message_type" => "ElasticGraphIndexingLatencies",
              "message_id" => "msg-bulk-latency",
              "event_type" => "Component",
              "event_id" => "Component:c-lat@v1",
              "schema_version" => (format == :json) ? 1 : nil,
              "latencies_in_ms_from" => {"originated_at" => 850},
              "slo_results" => {"originated_at" => "bad"},
              "result" => "success"
            }
          ])
        end
      end

      describe "ingestion edge cases" do
        it "preserves Unicode whitespace IDs such as U+00A0 while dropping ASCII-only whitespace derived IDs" do
          nbsp_id = "\u00A0"
          expect(Indexer::Operation::Update.doc_ids_from([" ", "\t", nbsp_id])).to eq([nbsp_id])

          process_indexing_events([
            build_upsert_event(:component, id: nbsp_id, name: "NBSP Component", __version: 1),
            build_upsert_event(:widget, id: "w-nbsp", component_ids: [" ", nbsp_id], __version: 1)
          ])

          hits = search_hits(indexer, "components", {query: {match_all: {}}})

          expect(hits.map { |h| h.fetch("_id") }).to eq([nbsp_id])
          expect(hits.first.fetch("_source")).to include("name" => "NBSP Component")
        end

        it "rolls leap-second 23:59:60Z timestamps over into the next rollover index", if: format == :json do
          leap_event = build_upsert_event(:widget, id: "w-leap", created_at: "2020-12-31T23:59:60Z", __version: 1)
          process_indexing_events([leap_event])

          hits_2020 = search_hits(indexer, "widgets_rollover__2020", {query: {ids: {values: ["w-leap"]}}})
          hits_2021 = search_hits(indexer, "widgets_rollover__2021", {query: {ids: {values: ["w-leap"]}}})

          expect(hits_2020).to be_empty
          expect(hits_2021.size).to eq(1)
          expect(hits_2021.first.fetch("_source").fetch("created_at")).to eq("2021-01-01T00:00:00.000Z")
        end

        it "routes non-JSON ingestion_format events to their registered adapter and fails loudly for unknown formats" do
          custom_adapter = Object.new
          custom_adapter.define_singleton_method(:normalize_event) do |event, skip_record_validation: false|
            Indexer::IngestionAdapter::NormalizationResult.valid(event, Indexer::RecordPreparer::Identity)
          end

          custom_indexer = build_indexer(
            ingestion_adapters_by_format: {"custom_wire" => custom_adapter}
          )

          custom_event = Indexer::Event.new(
            op: "upsert",
            type: "Component",
            id: "c-custom-wire",
            version: 1,
            record: {"id" => "c-custom-wire", "name" => "From Custom Format"},
            schema_version: nil,
            ingestion_format: "custom_wire"
          )

          custom_indexer.processor.process([custom_event], refresh_indices: true)

          hits = search_hits(custom_indexer, "components", {query: {ids: {values: ["c-custom-wire"]}}})

          expect(hits.size).to eq(1)
          expect(hits.first.fetch("_source")).to include("name" => "From Custom Format")

          unknown_event = custom_event.with(id: "c-unknown-wire", ingestion_format: "unknown_wire")
          expect {
            custom_indexer.processor.process([unknown_event], refresh_indices: true)
          }.to raise_error(
            Indexer::IndexingFailuresError,
            a_string_including('No ingestion adapter is registered for format "unknown_wire"')
          )
        end

        it "fails loudly when a scalar type references an unknown prepare_for_indexing_with extension" do
          expect {
            generate_schema_artifacts(extension_modules: ingestion_schema_definition_extension_modules) do |schema|
              schema.scalar_type "BrokenScalar" do |s|
                s.mapping type: "keyword"
                s.prepare_for_indexing_with "NonExistent::IndexingPreparer", defined_at: "non_existent/indexing_preparer"
              end
            end
          }.to raise_error(::LoadError, a_string_including("non_existent/indexing_preparer"))

          broken_scalar_metadata = SchemaArtifacts::RuntimeMetadata::ScalarType.load_many({
            "BrokenScalar" => {
              "coercion_adapter" => SchemaArtifacts::RuntimeMetadata::ScalarType::DEFAULT_COERCION_ADAPTER_REF,
              "indexing_preparer" => {
                "name" => "NonExistent::IndexingPreparer",
                "require_path" => "non_existent/indexing_preparer"
              }
            }
          }).fetch("BrokenScalar")

          expect {
            broken_scalar_metadata.load_indexing_preparer
          }.to raise_error(::LoadError, a_string_including("non_existent/indexing_preparer"))
        end
      end

      def search_hits(target_indexer, index_expression, body)
        target_indexer.datastore_core.clients_by_name.fetch("main")
          .msearch(body: [{index: index_expression}, body])
          .fetch("responses")
          .first
          .fetch("hits")
          .fetch("hits")
      end
    end
  end
end
