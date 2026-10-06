# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/proto_ingestion/indexer_extension"
require "elastic_graph/proto_ingestion/schema_definition/schema"
require "elastic_graph/schema_artifacts/runtime_metadata/component_extension"

module ElasticGraph
  module ProtoIngestion
    module SchemaDefinition
      # Extension module for {ElasticGraph::SchemaDefinition::Results} that adds proto schema generation support.
      module ResultsExtension
        # Returns the generated proto schema.
        #
        # @return [String] complete `proto3` schema file contents
        def proto_schema
          @proto_schema ||= protobuf_schema_generator.to_proto
        end

        # Returns proto field-number mappings suitable for artifact storage.
        #
        # @return [Hash<String, Object>]
        def proto_field_number_mappings
          # Numbers get assigned as `schema.proto` renders, so we must render before reading them.
          proto_schema
          protobuf_schema_generator.field_number_mappings_for_artifact
        end

        # Loads the existing proto before generation, invalidating any previously rendered result.
        # An artifact manager can be constructed after a caller has already read `proto_schema`.
        #
        # @param previous_proto [String] existing schema.proto contents
        # @return [void]
        # @api private
        def load_previous_proto_schema(previous_proto)
          extension_state = state # : ElasticGraph::SchemaDefinition::State & StateExtension
          ingestion_state = extension_state.proto_ingestion_state
          ingestion_state.previous_proto_schema = previous_proto
          @proto_schema = nil
          @protobuf_schema_generator = nil
        end

        private

        # Registers the protobuf indexer extension, configured with the ingestion facts that
        # protobuf descriptors cannot express. The configuration depends on the complete schema,
        # so it is added here rather than when {APIExtension} is extended onto the API.
        def build_runtime_metadata
          metadata = super
          extension = SchemaArtifacts::RuntimeMetadata::ComponentExtension.new({
            "name" => IndexerExtension.name,
            "require_path" => "elastic_graph/proto_ingestion/indexer_extension",
            "config" => protobuf_schema_generator.proto_ingestion_metadata.to_dumpable_hash
          })
          metadata.with(indexer_extension_modules: metadata.indexer_extension_modules + [extension])
        end

        def protobuf_schema_generator
          @protobuf_schema_generator ||= begin
            # The cast is needed because Steep can't see the `extend(StateExtension)` applied at
            # runtime in {APIExtension.extended}.
            extension_state = state # : ElasticGraph::SchemaDefinition::State & StateExtension

            # Resolve `sourced_from` update targets (via `ingestible_types_by_name`) before touching `all_types` so that `sourced_from`
            # validation errors take precedence over any errors raised while generating derived types.
            ingestible_types = ingestible_types_by_name

            Schema.new(
              state: extension_state,
              all_types: all_types,
              ingestion_state: extension_state.proto_ingestion_state,
              ingestible_types_by_name: ingestible_types
            )
          end
        end
      end
    end
  end
end
