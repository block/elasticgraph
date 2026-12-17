# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/proto_ingestion"
require "elastic_graph/proto_ingestion/proto_conversions"

module ElasticGraph
  module ProtoIngestion
    # Shared helpers for inspecting `Google::Protobuf` descriptors against ElasticGraph runtime metadata.
    # @private
    class Descriptors
      # Unwrapped metadata extracted from a protobuf field descriptor.
      # @private
      UnwrappedField = ::Data.define(:name, :presence_method, :list_depth, :leaf)

      # Resolved ElasticGraph type name and canonical built-in scalar name for a scalar field.
      # @private
      ScalarInfo = ::Data.define(:type_name, :scalar)

      def initialize(metadata)
        @metadata = metadata
        @package_prefix = "#{metadata.package_name}."
      end

      # Returns the ElasticGraph type name for a generated descriptor in this schema's protobuf package.
      def type_name(descriptor)
        descriptor.name.delete_prefix(@package_prefix)
      end

      # Returns whether a protobuf message field represents an ElasticGraph scalar leaf (such as
      # `google.protobuf.Timestamp` or a custom message scalar) rather than a composite schema message.
      def scalar_message?(message_descriptor, field_meta)
        !field_meta&.type.nil? || DEFAULT_SCALARS_BY_PROTO_TYPE.key?(message_descriptor.name)
      end

      # Returns whether `descriptor` is the message for a union or interface type.
      def abstract?(descriptor)
        !descriptor.lookup_oneof(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME).nil?
      end

      # Returns the concrete subtype message that an abstract-typed `message` selects, or `nil` when it selects none.
      def unwrap_abstract(message)
        alternative = message.public_send(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME)
        return nil unless alternative

        message.public_send(alternative)
      end

      # Returns the descriptors of the concrete types that a message of `descriptor` can hold.
      def concrete_descriptors(descriptor)
        oneof = descriptor.lookup_oneof(ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME)
        return [descriptor] unless oneof

        oneof.map { |field| field.subtype } # : ::Array[::Google::Protobuf::Descriptor]
      end

      def unwrap_field(descriptor, field)
        name = field.name
        presence_method = (field.label == :repeated) ? nil : :"has_#{name}?"

        list_depth = 0
        leaf = field
        while leaf.label == :repeated
          list_depth += 1
          break unless leaf.type == :message

          wrapper = leaf.subtype # : ::Google::Protobuf::Descriptor
          # Both names are fully qualified (package included). ElasticGraph emits nested list wrappers as
          # nested messages inside `descriptor`, whereas repeated object or scalar messages are siblings or external.
          break unless wrapper.name.start_with?("#{descriptor.name}.")

          leaf = wrapper.lookup(ProtoConversions::LIST_WRAPPER_VALUES_FIELD_NAME) # : ::Google::Protobuf::FieldDescriptor
        end

        UnwrappedField.new(name: name, presence_method: presence_method, list_depth: list_depth, leaf: leaf)
      end

      def scalar_info(leaf_field, field_meta)
        message_descriptor = if leaf_field.type == :message
          leaf_field.subtype # : ::Google::Protobuf::Descriptor
        end
        if (type_name = field_meta&.type)
          scalar = @metadata.types_by_name.fetch(type_name).scalar
        end

        proto_type = message_descriptor ? message_descriptor.name : leaf_field.type.to_s
        type_name ||= DEFAULT_SCALARS_BY_PROTO_TYPE.fetch(proto_type)
        scalar ||= type_name
        ScalarInfo.new(type_name: type_name, scalar: scalar)
      end
    end
  end
end
