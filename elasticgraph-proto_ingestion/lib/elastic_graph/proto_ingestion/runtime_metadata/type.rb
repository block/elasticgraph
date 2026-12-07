# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/proto_ingestion/runtime_metadata/field"
require "elastic_graph/schema_artifacts/runtime_metadata/extension"
require "elastic_graph/schema_artifacts/runtime_metadata/extension_loader"

module ElasticGraph
  module ProtoIngestion
    module RuntimeMetadata
      # Ingestion facts for a scalar, enum, or message type.
      #
      # `validator_ref` references a {ScalarValidatorInterface} implementation that checks this scalar's protobuf values.
      #
      # @private
      Type = ::Data.define(:fields_by_name, :non_standard_enum_values_by_name, :scalar, :validator_ref) do
        # @implements Type

        def self.load_validator_from(validator_ref)
          loader = (@validator_extension_loader ||= SchemaArtifacts::RuntimeMetadata::ExtensionLoader.new(ScalarValidatorInterface))
          SchemaArtifacts::RuntimeMetadata::Extension.load_from_hash(validator_ref, via: loader)
        end

        def self.from_hash(hash)
          fields = hash["fields_by_name"] || {} # : ::Hash[::String, untyped]
          enum_values = hash["non_standard_enum_values_by_name"] || {} # : ::Hash[::String, ::String]
          new(
            fields_by_name: fields.transform_values { |field| Field.from_hash(field) },
            non_standard_enum_values_by_name: enum_values,
            scalar: hash["scalar"],
            validator_ref: hash["validator"]
          )
        end

        def load_validator
          ref = validator_ref
          Type.load_validator_from(ref) if ref
        end

        def to_dumpable_hash
          {
            "fields_by_name" => fields_by_name.sort.to_h.transform_values(&:to_dumpable_hash),
            "non_standard_enum_values_by_name" => non_standard_enum_values_by_name,
            "scalar" => scalar,
            "validator" => validator_ref
          }
        end

        def empty?
          fields_by_name.empty? && non_standard_enum_values_by_name.empty? && scalar.nil? && validator_ref.nil?
        end
      end

      # Defines the interface that a scalar type's protobuf validator implements.
      #
      # @private
      class ScalarValidatorInterface
        def self.valid?(value)
        end
      end
    end
  end
end
