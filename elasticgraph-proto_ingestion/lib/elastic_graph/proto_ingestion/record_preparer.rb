# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/constants"
require "elastic_graph/indexer/indexing_preparers/date_time"
require "elastic_graph/proto_ingestion"
require "elastic_graph/proto_ingestion/proto_conversions"
require "elastic_graph/proto_ingestion/runtime_metadata/schema"
require "elastic_graph/support/thread_safe_cache"
require "google/protobuf"
require "json"

module ElasticGraph
  module ProtoIngestion
    # Prepares native protobuf messages directly into datastore records. Message descriptors supply
    # the structure once per message class, and runtime metadata supplies the ElasticGraph ingestion
    # facts that descriptors cannot express.
    # @private
    class RecordPreparer
      def initialize(schema_artifacts)
        @metadata = RuntimeMetadata::Schema.from_schema_artifacts(schema_artifacts)
        @scalar_types_by_name = schema_artifacts.runtime_metadata.scalar_types_by_name
        @types = Support::ThreadSafeCache.new # : Support::ThreadSafeCache[::Class, typePlan]
        @enums = Support::ThreadSafeCache.new # : Support::ThreadSafeCache[::Google::Protobuf::EnumDescriptor, ::Hash[::Symbol, ::String?]]
      end

      # Implements the indexer's record-preparer interface without an intermediate public record hash.
      # Does not mutate the native message or its nested values.
      def prepare_for_index(_type_name, message, mapping_properties)
        type = resolve_type(message.class.descriptor)
        type.prepare(message, mapping_properties)
      end

      private

      # Resolved once per protobuf message class (together with all nested message types) so
      # preparation acquires the `@types` lock once per root record and never re-inspects descriptors.
      # @private
      Type = ::Data.define(:name, :fields) do
        # @implements Type

        def prepare(message, mapping_properties)
          prepared = {} # : ::Hash[::String, untyped]
          fields.each { |field| field.prepare_into(prepared, message, mapping_properties) }

          typename_type = mapping_properties&.dig("__typename", "type")
          if typename_type && typename_type != "constant_keyword"
            prepared["__typename"] = name
          end

          prepared
        end
      end

      # Prepares a message of a union or interface type by dispatching its `value` oneof
      # to the pre-resolved concrete `Type` for the active alternative.
      # @private
      AbstractType = ::Data.define(:types_by_alternative) do
        # @implements AbstractType

        def prepare(message, mapping_properties)
          alternative = message.public_send(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME)
          return nil unless alternative

          types_by_alternative.fetch(alternative).prepare(message.public_send(alternative), mapping_properties)
        end
      end

      # @private
      Field = ::Data.define(:name, :name_in_index, :presence_method, :list_depth, :leaf_preparer, :child_type) do
        # @implements Field

        # Adds this field's prepared value to `prepared`, unless `message` leaves this singular field unset.
        def prepare_into(prepared, message, mapping_properties)
          return if presence_method && !message.public_send(presence_method)

          nested_mapping = child_type ? mapping_properties&.dig(name_in_index, "properties") : nil
          prepared[name_in_index] = prepare_value(message[name], nested_mapping, list_depth)
        end

        private

        def prepare_value(value, nested_mapping, depth)
          if depth > 0
            return value.map do |item|
              prepare_value((depth > 1) ? item[ProtoConversions::LIST_WRAPPER_VALUES_FIELD_NAME] : item, nested_mapping, depth - 1)
            end
          end

          if (child = child_type)
            child.prepare(value, nested_mapping)
          else
            preparer = leaf_preparer # : ^(untyped) -> untyped
            preparer.call(value)
          end
        end
      end
      private_constant :Type, :AbstractType, :Field

      def resolve_type(descriptor)
        @types.fetch_or_store(descriptor.msgclass) { build_type(descriptor) }
      end

      def build_type(descriptor)
        if (oneof = descriptor.lookup_oneof(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME))
          types_by_alternative = {} # : ::Hash[::Symbol, Type | AbstractType]
          oneof.each do |field|
            subtype = field.subtype # : ::Google::Protobuf::Descriptor
            types_by_alternative[field.name.to_sym] = resolve_type(subtype)
          end
          return AbstractType.new(types_by_alternative)
        end

        name = type_name_for(descriptor)
        overrides = @metadata.types_by_name[name]&.fields_by_name || {}
        fields = descriptor.map do |entry|
          field = entry # : ::Google::Protobuf::FieldDescriptor
          build_field(descriptor, field, overrides[field.name])
        end

        Type.new(name, fields)
      end

      def build_field(descriptor, field, field_meta)
        name = field.name
        name_in_index = field_meta&.name_in_index || name
        presence_method = (field.label == :repeated) ? nil : :"has_#{name}?"

        list_depth = 0
        leaf = field
        while leaf.label == :repeated
          list_depth += 1
          break unless leaf.type == :message

          wrapper = leaf.subtype # : ::Google::Protobuf::Descriptor
          break unless wrapper.name.start_with?("#{descriptor.name}.")

          leaf = wrapper.lookup(ProtoConversions::LIST_WRAPPER_VALUES_FIELD_NAME) # : ::Google::Protobuf::FieldDescriptor
        end

        case leaf.type
        when :enum
          enum_descriptor = leaf.subtype # : ::Google::Protobuf::EnumDescriptor
          enum_values = build_enum(enum_descriptor)
          # Events with unknown enum numbers are rejected before preparation.
          leaf_preparer = ->(value) { enum_values.fetch(value) }
        when :message
          message_descriptor = leaf.subtype # : ::Google::Protobuf::Descriptor
          if message_descriptor.name.start_with?("#{@metadata.package_name}.")
            child_type = resolve_type(message_descriptor)
          else
            leaf_preparer = build_scalar_preparer(leaf, field_meta, message_descriptor: message_descriptor)
          end
        else
          leaf_preparer = build_scalar_preparer(leaf, field_meta)
        end

        Field.new(name, name_in_index, presence_method, list_depth, leaf_preparer, child_type)
      end

      def build_enum(descriptor)
        @enums.fetch_or_store(descriptor) do
          name = type_name_for(descriptor)
          overrides = @metadata.types_by_name[name]&.non_standard_enum_values_by_name || {}
          entries = descriptor.to_h
          prefix = ProtoConversions.enum_value_prefix(name)

          entries.to_h do |symbol, number|
            key = symbol.to_s
            [symbol, (number == 0) ? nil : (overrides[key] || ProtoConversions.enum_value_to_eg_name(key, prefix))]
          end
        end
      end

      def build_scalar_preparer(leaf_field, field_meta, message_descriptor: nil)
        if (type_name = field_meta&.type)
          scalar = @metadata.types_by_name.fetch(type_name).scalar
        end

        proto_type = message_descriptor ? message_descriptor.name : leaf_field.type.to_s
        type_name ||= DEFAULT_SCALARS_BY_PROTO_TYPE.fetch(proto_type)
        preparer = @scalar_types_by_name.fetch(type_name).load_indexing_preparer.extension_class # : singleton(SchemaArtifacts::RuntimeMetadata::ScalarIndexingPreparerInterface)

        if message_descriptor&.name == "google.protobuf.Timestamp" && preparer == Indexer::IndexingPreparers::DateTime
          # Produces what `IndexingPreparers::DateTime` would, without formatting and then re-parsing an ISO 8601 string.
          ->(value) { ::Time.at(value.seconds, value.nanos, :nsec, in: "UTC").iso8601(DATE_TIME_PRECISION) }
        elsif message_descriptor
          # Message scalars (such as `google.protobuf.Duration`) are prepared from their protobuf JSON form.
          # `emit_defaults` keeps zero-valued fields, which the canonical form omits.
          ->(value) { preparer.prepare_for_indexing(::JSON.parse(::Google::Protobuf.encode_json(value, emit_defaults: true))) }
        elsif scalar == "Untyped"
          ->(value) { preparer.prepare_for_indexing(::JSON.parse(value)) }
        else
          ->(value) { preparer.prepare_for_indexing(value) }
        end
      end

      def type_name_for(descriptor)
        descriptor.name.delete_prefix("#{@metadata.package_name}.")
      end
    end
  end
end
