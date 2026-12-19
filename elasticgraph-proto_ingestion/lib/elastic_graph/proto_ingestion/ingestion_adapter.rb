# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/constants"
require "elastic_graph/indexer/event"
require "elastic_graph/indexer/ingestion_adapter"
require "elastic_graph/indexer/operation/update"
require "elastic_graph/proto_ingestion/descriptors"
require "elastic_graph/proto_ingestion/proto_conversions"
require "elastic_graph/proto_ingestion/record_preparer"
require "elastic_graph/proto_ingestion/record_validator"
require "elastic_graph/proto_ingestion/runtime_metadata/schema"
require "google/protobuf"

module ElasticGraph
  module ProtoIngestion
    # Ingestion adapter for events whose record is a protobuf message: it checks that the message matches the event's
    # type, unwraps an abstract-typed record to its concrete subtype, and checks the routing values and rollover
    # timestamps that the datastore request needs. Made available to the indexer by the {IndexerExtension} that
    # {SchemaDefinition::APIExtension} registers.
    class IngestionAdapter
      # Shorthand for the result type defined by the indexer's ingestion adapter interface.
      NormalizationResult = Indexer::IngestionAdapter::NormalizationResult
      private_constant :NormalizationResult

      # Matches the values that JSON ingestion accepts for a routing field.
      NON_WHITE_SPACE_REGEX = ::Regexp.new(HAS_NON_WHITE_SPACE_REGEX)

      # Format checks for rollover timestamp scalars whose protobuf type accepts values the datastore request rejects.
      # `RecordValidator` checks these formats too, but sampling can skip it.
      TIMESTAMP_CHECKS_BY_SCALAR = {
        "Date" => ->(value) { RecordValidator.valid_date?(value) }
      }.freeze # : ::Hash[::String, ^(untyped) -> boolish]
      private_constant :NON_WHITE_SPACE_REGEX, :TIMESTAMP_CHECKS_BY_SCALAR

      # @param schema_artifacts [SchemaArtifacts::FromDisk] generated schema artifacts
      def initialize(schema_artifacts:)
        @metadata = RuntimeMetadata::Schema.from_schema_artifacts(schema_artifacts)
        @descriptors = Descriptors.new(@metadata)
        @record_preparer = RecordPreparer.new(
          metadata: @metadata,
          descriptors: @descriptors,
          scalar_types_by_name: schema_artifacts.runtime_metadata.scalar_types_by_name
        )
        @validator = RecordValidator.new(@metadata)
        @update_targets_by_type = schema_artifacts.runtime_metadata.object_types_by_name
          .transform_values(&:update_targets)
          .reject { |_, targets| targets.empty? }
      end

      # Validates the protobuf record and prepares the event for indexing.
      # @param event [Indexer::Event] a protobuf indexing event with a validated envelope
      # @param skip_record_validation [Boolean] whether to omit semantic record validation. The routing and rollover
      #   checks run either way, because each guards a value the datastore request needs.
      # @return [Indexer::IngestionAdapter::NormalizationResult] validation and normalized event
      def normalize_event(event, skip_record_validation: false)
        record = event.record
        expected_name = "#{@metadata.package_name}.#{event.type}"
        unless record.is_a?(::Google::Protobuf::MessageExts) && record.class.descriptor.name == expected_name
          return invalid(event, "Expected a protobuf message of type #{expected_name}.")
        end

        type = event.type
        if @descriptors.abstract?(record.class.descriptor)
          record = @descriptors.unwrap_abstract(record)
          return invalid(event, "An abstract record must select a concrete subtype.") unless record

          type = @descriptors.type_name(record.class.descriptor)
        end

        update_targets = @update_targets_by_type[type]
        return invalid(event, "`#{type}` is not ingestible.") unless update_targets

        if (error = @validator.error_for(record, wire_contract_only: skip_record_validation))
          return invalid(event, error)
        end

        record = record.dup
        record["id"] = event.id
        if (error = update_targets.lazy.filter_map { |target| update_target_error_for(target, record) }.first)
          return invalid(event, error)
        end

        NormalizationResult.valid(event.with(record: record, type: type), @record_preparer)
      end

      private

      # The public field names of a path of index field names, and the values at that path in a record.
      # @private
      ResolvedPath = ::Data.define(:public_path, :values, :leaf_field, :leaf_field_meta)
      private_constant :ResolvedPath

      # Checks the values that the datastore request for `target` needs, so that a bad value fails this one event
      # instead of the whole bulk request. A target with no IDs builds no operations, so it needs no other value.
      def update_target_error_for(target, record)
        return nil if Indexer::Operation::Update.doc_ids_from(resolve_path(record, target.id_source).values).empty?

        routing_error_for(record, target.routing_value_source) ||
          rollover_error_for(record, target.rollover_timestamp_value_source)
      end

      def routing_error_for(record, path)
        return nil unless path

        resolved = resolve_path(record, path)
        return nil if resolved.values.any? { |value| NON_WHITE_SPACE_REGEX.match?(value.to_s) }

        "record.#{resolved.public_path.join(".")} must be non-blank to route the record."
      end

      def rollover_error_for(record, path)
        return nil unless path

        resolved = resolve_path(record, path)
        timestamp = resolved.values.first
        return "record.#{resolved.public_path.join(".")} is required to select a rollover index." if timestamp.nil?

        check = TIMESTAMP_CHECKS_BY_SCALAR[@descriptors.scalar_info(resolved.leaf_field, resolved.leaf_field_meta).scalar]
        return nil if check.nil? || check.call(timestamp)

        "record.#{resolved.public_path.join(".")} must be a valid date to select a rollover index."
      end

      # Resolves a path of index field names against `record`. Each message along the path is read with its own
      # descriptor, so a union field can select a subtype that lacks the path's next field.
      def resolve_path(record, path)
        initial = [
          ResolvedPath.new(public_path: [], values: [record], leaf_field: nil, leaf_field_meta: nil),
          [record.class.descriptor]
        ] # : [ResolvedPath, ::Array[::Google::Protobuf::Descriptor]]

        path.split(".").reduce(initial) do |state, name_in_index|
          resolved, descriptors = state
          field, field_meta = descriptors.lazy.filter_map { |descriptor| field_for(descriptor, name_in_index) }.first
          messages = resolved.values.filter_map { |message| concrete(message) }
          values = messages.flat_map { |message| values_at(message, name_in_index) }
          subtype = (field.type == :message) ? field.subtype : nil # : ::Google::Protobuf::Descriptor?

          [
            ResolvedPath.new(public_path: resolved.public_path + [field.name], values: values, leaf_field: field, leaf_field_meta: field_meta),
            subtype ? @descriptors.concrete_descriptors(subtype) : []
          ]
        end.first
      end

      def field_for(descriptor, name_in_index)
        fields_meta = @metadata.types_by_name[@descriptors.type_name(descriptor)]&.fields_by_name || {}
        public_name, field_meta = fields_meta.find { |_, meta| meta.name_in_index == name_in_index } || [name_in_index, fields_meta[name_in_index]]
        field = descriptor.lookup(public_name)
        field && [field, field_meta]
      end

      def values_at(message, name_in_index)
        field, _ = field_for(message.class.descriptor, name_in_index)
        return [] unless field
        return message[field.name].to_a if field.label == :repeated

        message.public_send(:"has_#{field.name}?") ? [message[field.name]] : []
      end

      def concrete(message)
        @descriptors.abstract?(message.class.descriptor) ? @descriptors.unwrap_abstract(message) : message
      end

      def invalid(event, message)
        NormalizationResult.invalid(validation_target: "#{event.type} record", message: message)
      end

      # simplecov:disable -- this should not be called. Instead, it exists to guard against wrongly raising an error from this class.
      def raise(*args)
        super("`raise` was called on `ProtoIngestion::IngestionAdapter`, but should not. Instead, return " \
          "`NormalizationResult.invalid(...)` so that we can accumulate all invalid events and allow " \
          "the valid events to still be processed.")
      end
      # simplecov:enable
    end
  end
end
