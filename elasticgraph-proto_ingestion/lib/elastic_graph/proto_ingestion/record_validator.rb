# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/proto_ingestion"
require "elastic_graph/proto_ingestion/descriptors"
require "elastic_graph/proto_ingestion/proto_conversions"
require "elastic_graph/proto_ingestion/runtime_metadata/schema"
require "elastic_graph/support/thread_safe_cache"

module ElasticGraph
  module ProtoIngestion
    # Checks ElasticGraph constraints which the protobuf wire format cannot express.
    # Protobuf decoding already checks primitive wire types; this walk checks enum membership
    # and runs the protobuf validator that each scalar type registers. Generated fields are
    # optional to keep accepting historical publishers, so GraphQL nullability is not checked.
    # @private
    class RecordValidator
      def initialize(metadata)
        @metadata = metadata
        @descriptors = Descriptors.new(metadata)
        @types = Support::ThreadSafeCache.new # : Support::ThreadSafeCache[::Class, typePlan]
      end

      def error_for(message)
        type = resolve_type(message.class.descriptor)
        type.error_for(message, "record")
      end

      private

      # Resolved once per protobuf message class (together with all nested message types) so
      # validation acquires the `@types` lock once per root record and never re-inspects descriptors.
      # @private
      Type = ::Data.define(:fields) do
        # @implements Type

        def error_for(message, path)
          fields.each do |field|
            if (error = field.error_for(message, path))
              return error
            end
          end
          nil
        end
      end

      # Validates a message of a union or interface type by dispatching its `value` oneof
      # to the pre-resolved concrete `Type` for the active alternative.
      # @private
      AbstractType = ::Data.define(:types_by_alternative) do
        # @implements AbstractType

        def error_for(message, path)
          alternative = message.public_send(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME)
          return nil unless alternative

          types_by_alternative.fetch(alternative).error_for(message.public_send(alternative), path)
        end
      end

      # @private
      Field = ::Data.define(:name, :presence_method, :list_depth, :error_suffix, :leaf_check, :child_type) do
        # @implements Field

        # Returns the first validation error for this field on `message`, or `nil` when valid or skipped.
        def error_for(message, path)
          return nil if presence_method && !message.public_send(presence_method)

          validate_value(message[name], list_depth, "#{path}.#{name}")
        end

        private

        def validate_value(value, depth, path)
          if depth > 0
            value.each_with_index do |item, index|
              nested = (depth > 1) ? item[ProtoConversions::LIST_WRAPPER_VALUES_FIELD_NAME] : item
              if (error = validate_value(nested, depth - 1, "#{path}[#{index}]"))
                return error
              end
            end
            return nil
          end

          if (child = child_type)
            child.error_for(value, path)
          else
            check = leaf_check # : ^(untyped) -> boolish
            "#{path} #{error_suffix}" unless check.call(value)
          end
        end
      end
      private_constant :Type, :AbstractType, :Field

      def resolve_type(descriptor)
        @types.fetch_or_store(descriptor.msgclass) { build_type(descriptor) }
      end

      def build_type(descriptor)
        if (oneof = descriptor.lookup_oneof(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME))
          types_by_alternative = {} # : ::Hash[::Symbol, typePlan]
          oneof.each do |field|
            subtype = field.subtype # : ::Google::Protobuf::Descriptor
            types_by_alternative[field.name.to_sym] = resolve_type(subtype)
          end
          return AbstractType.new(types_by_alternative)
        end

        name = @descriptors.type_name(descriptor)
        overrides = @metadata.types_by_name[name]&.fields_by_name || {}
        fields = descriptor.filter_map do |entry|
          field = entry # : ::Google::Protobuf::FieldDescriptor
          build_field(descriptor, field, overrides[field.name])
        end
        Type.new(fields)
      end

      def build_field(descriptor, field, field_meta)
        info = @descriptors.unwrap_field(descriptor, field)
        leaf = info.leaf

        case leaf.type
        when :enum
          enum_descriptor = leaf.subtype # : ::Google::Protobuf::EnumDescriptor
          valid_symbols = enum_descriptor.to_h.keys.to_set
          Field.new(info.name, info.presence_method, info.list_depth, "has an unknown enum value.", ->(value) { valid_symbols.include?(value) }, nil)
        when :message
          message_descriptor = leaf.subtype # : ::Google::Protobuf::Descriptor
          if @descriptors.scalar_message?(message_descriptor, field_meta)
            build_scalar_field(info, leaf, field_meta)
          else
            Field.new(info.name, info.presence_method, info.list_depth, nil, nil, resolve_type(message_descriptor))
          end
        else
          build_scalar_field(info, leaf, field_meta)
        end
      end

      def build_scalar_field(info, leaf_field, field_meta)
        scalar_info = @descriptors.scalar_info(leaf_field, field_meta)
        scalar_type = @metadata.types_by_name[scalar_info.type_name]
        validator = scalar_type&.load_validator&.extension_class # : singleton(RuntimeMetadata::ScalarValidatorInterface)?
        return nil unless scalar_type && validator

        Field.new(
          info.name,
          info.presence_method,
          info.list_depth,
          "is not a valid #{scalar_info.type_name}.",
          ->(value) { validator.valid?(value) },
          nil
        )
      end
    end
  end
end
