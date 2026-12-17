# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/proto_ingestion/indexer_extension"
require "elastic_graph/spec_support/proto_publisher"
require "elastic_graph/support/casing"

module ElasticGraph
  module ProtoIngestion
    RSpec.describe "Protobuf indexing parity", :builds_indexer, :factories do
      let(:indexer) { build_indexer(schema_artifacts: stock_schema_artifacts) }
      let(:publisher) { SpecSupport::ProtoPublisher.new(stock_schema_artifacts) }

      # Every stock type that events can update, so that a new stock type gets a parity check.
      ingestible_types = CommonSpecHelpers.stock_schema_artifacts.runtime_metadata.object_types_by_name
        .reject { |_, type| type.update_targets.empty? }
        .keys.sort

      # `WidgetCurrency` is only derived from `Widget` events, so no factory publishes it.
      it "has a factory for every ingestible stock type except those that only derived indexing updates" do
        expect(ingestible_types.reject { |type| ::FactoryBot.factories.registered?(Support::Casing.to_snake(Support::Casing.uncapitalize(type))) }).to eq(["WidgetCurrency"])
      end

      (ingestible_types - ["WidgetCurrency"]).each do |type|
        it "builds the same datastore operations for a #{type} published as JSON or protobuf" do
          event = build_upsert_event(Support::Casing.to_snake(Support::Casing.uncapitalize(type)).to_sym)
          json = indexer.operation_factory.build(event)
          proto = indexer.operation_factory.build(publisher.round_trip(event))

          expect(json.failed_event_error).to be_nil
          expect(proto.failed_event_error).to be_nil
          expect(proto.operations.map(&:to_datastore_bulk)).to eq(json.operations.map(&:to_datastore_bulk))
        end
      end

      it "builds no derived operations when the record omits its derived IDs" do
        event = publisher.round_trip(build_upsert_event(:widget, __exclude_fields: [:cost, :cost_currency_introduced_on]))

        result = indexer.operation_factory.build(event)

        expect(result.failed_event_error).to be_nil
        expect(result.operations.map { |op| op.update_target.type }).to eq(["Widget"])
      end
    end
  end
end
