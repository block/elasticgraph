# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/support/casing"

module ElasticGraph
  module ProtoIngestion
    # Shared conversions between protobuf names and ElasticGraph names. The schema generator and the code
    # that reads protobuf messages both use these, so that a change to a generated name changes both.
    #
    # @private
    module ProtoConversions
      # The name of the `oneof` through which a message for an abstract type holds its concrete subtype.
      ABSTRACT_TYPE_ONEOF_NAME = "value"

      # The name of the repeated field in each message that wraps an inner list of a nested list.
      LIST_WRAPPER_VALUES_FIELD_NAME = "values"

      # Returns the prefix that the protobuf values of the named enum type start with.
      #
      # @param enum_type_name [String] name of the ElasticGraph enum type
      # @return [String]
      def self.enum_value_prefix(enum_type_name)
        Support::Casing.to_upper_snake(enum_type_name)
      end

      # Recovers a standard ElasticGraph enum value name by removing its enum's prefix.
      # Non-standard names must be looked up in runtime metadata instead.
      #
      # @param proto_name [String] protobuf enum value name
      # @param enum_value_prefix [String] normalized prefix of the containing enum
      # @return [String]
      def self.enum_value_to_eg_name(proto_name, enum_value_prefix)
        proto_name.delete_prefix("#{enum_value_prefix}_")
      end
    end
  end
end
