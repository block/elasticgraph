# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/indexer/event"
require "elastic_graph/proto_ingestion/indexer_extension"
require "elastic_graph/proto_ingestion/ingestion_adapter"
require "elastic_graph/spec_support/proto_publisher"

module ElasticGraph
  module ProtoIngestion
    RSpec.describe IngestionAdapter, :builds_indexer, :factories do
      let(:indexer) { build_indexer(schema_artifacts: @schema_artifacts) }

      context "with the stock schema" do
        before(:context) do
          @schema_artifacts = stock_schema_artifacts
          @publisher = SpecSupport::ProtoPublisher.new(@schema_artifacts)
        end

        it "requires rollover timestamps even when record validation is sampled out" do
          event = @publisher.round_trip(build_upsert_event(:widget, __exclude_fields: [:created_at]))

          expect(sampled_out_failure_for(event)).to eq "Malformed Widget record. record.created_at is required to select a rollover index."
        end

        it "rejects a record that omits its routing value" do
          event = @publisher.round_trip(build_upsert_event(:widget, __exclude_fields: [:workspace_id]))

          expect(failure_for(event)).to eq "Malformed Widget record. record.workspace_id must be non-blank to route the record."
        end

        it "rejects a record with a blank routing value" do
          event = @publisher.round_trip(build_upsert_event(:widget, workspace_id: "  "))

          expect(failure_for(event)).to eq "Malformed Widget record. record.workspace_id must be non-blank to route the record."
        end

        it "rejects a record that omits the routing value of a derived update target" do
          event = @publisher.round_trip(build_upsert_event(:widget, __exclude_fields: [:cost_currency_primary_continent]))

          expect(failure_for(event)).to eq "Malformed Widget record. record.cost_currency_primary_continent must be non-blank to route the record."
        end

        it "rejects a `Date` rollover timestamp that is not a valid date" do
          event = @publisher.round_trip(build_upsert_event(:team, formed_on: "2024-02-30"))

          expect(failure_for(event)).to eq "Malformed Team record. record.formed_on must be a valid date to select a rollover index."
        end
      end

      context "with a schema covering each kind of record the adapter rejects" do
        # Defining the schema dominates each example's run time, and examples only read it, so we define it once.
        before(:context) do
          @schema_artifacts = generate_schema_artifacts(extension_modules: [SchemaDefinition::APIExtension]) do |schema|
            schema.proto_schema_artifacts package_name: "elasticgraph"

            schema.object_type("Box") do |type|
              type.field "id", "ID!"
              type.field "width", "Int", name_in_index: "private_width"
            end

            schema.object_type("Sphere") do |type|
              type.field "id", "ID!"
            end

            schema.union_type("Shape") do |type|
              type.subtypes "Box", "Sphere"
              type.index "shapes"
            end

            schema.object_type("Attachment") { |type| type.field "label", "String" }

            schema.object_type "Product" do |type|
              type.field "id", "ID!"
              type.field "name", "String!", name_in_index: "private_name"
              type.field "shape", "Shape"
              type.field "attachment", "Attachment"
              type.index "products"
            end
          end
          @publisher = SpecSupport::ProtoPublisher.new(@schema_artifacts)
        end

        it "copies the envelope `id` into the prepared record" do
          result = indexer.operation_factory.build(publish({"name" => "p"}))

          expect(result.failed_event_error).to be_nil
          expect(result.operations.map(&:prepared_record)).to eq([{"id" => "p1", "private_name" => "p"}])
        end

        it "does not mutate the published record" do
          event = publish

          indexer.operation_factory.build(event)

          expect(event.record.id).to eq("")
        end

        it "rejects a record that is not a protobuf message" do
          expect(failure_for(publish.with(record: {}))).to eq "Malformed Product record. Expected a protobuf message of type elasticgraph.Product."
        end

        it "rejects a protobuf record of a different type than the event" do
          event = publish
          shape = event.record.class.descriptor.lookup("shape").subtype.msgclass.new

          expect(failure_for(event.with(record: shape))).to eq "Malformed Product record. Expected a protobuf message of type elasticgraph.Product."
        end

        it "indexes an abstract-typed root record as its concrete subtype" do
          event = publish({"__typename" => "Box", "width" => 2}, type: "Shape")

          result = indexer.operation_factory.build(event)

          expect(result.failed_event_error).to be_nil
          expect(result.operations.map(&:prepared_record)).to contain_exactly(include("id" => "p1", "private_width" => 2, "__typename" => "Box"))
        end

        it "reports a sampled-out abstract-typed root record under the event's type, which selects the sampling percent" do
          event = publish({"__typename" => "Box", "width" => 2}, type: "Shape")

          expect(sampled_out_build(event).type_with_skipped_validation).to eq("Shape")
        end

        it "rejects an abstract-typed root record that has no concrete subtype set" do
          event = publish({"__typename" => "Box"}, type: "Shape")

          expect(failure_for(event.with(record: event.record.class.new))).to eq "Malformed Shape record. An abstract record must select a concrete subtype."
        end

        it "rejects an event for an embedded type that has no index" do
          event = publish({"attachment" => {"label" => "sample"}})

          expect(failure_for(event.with(type: "Attachment", record: event.record.attachment))).to eq "Malformed Attachment record. `Attachment` is not ingestible."
        end
      end

      context "with a rollover timestamp under a union field whose subtypes differ" do
        before(:context) do
          @schema_artifacts = generate_schema_artifacts(extension_modules: [SchemaDefinition::APIExtension]) do |schema|
            schema.object_type("Bare") { |type| type.field "note", "String" }
            schema.object_type("Stamped") { |type| type.field "at", "DateTime", name_in_index: "timestamp" }
            schema.union_type("Occurrence") { |type| type.subtypes "Bare", "Stamped" }
            schema.object_type "Item" do |type|
              type.field "id", "ID!"
              type.field "stamp", "Occurrence", name_in_index: "private_stamp"
              type.index("items") { |index| index.rollover :yearly, "stamp.at" }
            end
          end
          @publisher = SpecSupport::ProtoPublisher.new(@schema_artifacts)
        end

        it "accepts a record whose union field selects the subtype that has the rollover timestamp" do
          event = publish({"stamp" => {"__typename" => "Stamped", "at" => "2024-05-01T00:00:00Z"}}, type: "Item")

          expect(failure_for(event)).to be_nil
        end

        it "reports the public path to the rollover timestamp when the union field is absent" do
          expect(failure_for(publish({}, type: "Item"))).to eq "Malformed Item record. record.stamp.at is required to select a rollover index."
        end

        it "reports the public path to the rollover timestamp when the union field selects a subtype without it" do
          event = publish({"stamp" => {"__typename" => "Bare", "note" => "n"}}, type: "Item")

          expect(failure_for(event)).to eq "Malformed Item record. record.stamp.at is required to select a rollover index."
        end

        it "reports the public path to the rollover timestamp when it is absent from the selected subtype" do
          event = publish({"stamp" => {"__typename" => "Stamped"}}, type: "Item")

          expect(failure_for(event)).to eq "Malformed Item record. record.stamp.at is required to select a rollover index."
        end
      end

      context "with a repeated derived `id_source` targeting a rollover index" do
        before(:context) do
          @schema_artifacts = generate_schema_artifacts(extension_modules: [SchemaDefinition::APIExtension]) do |schema|
            schema.object_type "Tag" do |type|
              type.field "id", "ID!"
              type.field "created_at", "DateTime"
              type.field "item_name", "String" do |field|
                field.sourced_from "item", "name"
              end
              type.relates_to_one "item", "Item", via: "tag_ids", dir: :in do |relationship|
                relationship.equivalent_field "created_at"
              end
              type.index("tags") do |index|
                index.rollover :yearly, "created_at"
                index.has_had_multiple_sources!
              end
            end

            schema.object_type "Item" do |type|
              type.field "id", "ID!"
              type.field "name", "String"
              type.field "tag_ids", "[ID!]"
              type.field "created_at", "DateTime"
              type.relates_to_many "tags", "Tag", via: "tag_ids", dir: :out, singular: "tag"
              type.index "items"
            end
          end
          @publisher = SpecSupport::ProtoPublisher.new(@schema_artifacts)
        end

        it "does not require the rollover timestamp when the repeated `id_source` is empty" do
          expect(failure_for(publish({"tag_ids" => []}, type: "Item"))).to be_nil
        end

        it "does not require the rollover timestamp when the repeated `id_source` has only blank values, since the indexer skips blank IDs" do
          expect(failure_for(publish({"tag_ids" => [" "]}, type: "Item"))).to be_nil
        end

        it "requires the rollover timestamp when the repeated `id_source` has values" do
          expect(failure_for(publish({"tag_ids" => ["t1"]}, type: "Item"))).to eq "Malformed Item record. record.created_at is required to select a rollover index."
        end
      end

      # Publishes `record` through real protobuf encoding.
      def publish(record = {}, type: "Product")
        @publisher.round_trip(Indexer::Event.new(
          op: "upsert", type: type, id: "p1", version: 1,
          record: record, schema_version: nil, ingestion_format: "proto"
        ))
      end

      def failure_for(event)
        indexer.operation_factory.build(event).failed_event_error&.main_message
      end

      # We deliberately construct this indexer without going through `build_indexer`. The
      # `skip_record_validation_percents_by_type` knob is intentionally not exposed via spec helpers so that
      # tests cannot silently weaken validation; enabling it must be a visible, deliberate choice
      # in each spec that exercises it.
      def sampled_out_failure_for(event)
        sampled_out_build(event).failed_event_error.main_message
      end

      def sampled_out_build(event)
        sampled_out_indexer = Indexer.new(
          datastore_core: build_datastore_core(schema_artifacts: @schema_artifacts),
          config: Indexer::Config.new(
            latency_slo_thresholds_by_timestamp_in_ms: {},
            skip_derived_indexing_type_updates: {},
            skip_record_validation_percents_by_type: {event.type => 100}
          )
        )

        sampled_out_indexer.operation_factory.build(event)
      end
    end
  end
end
