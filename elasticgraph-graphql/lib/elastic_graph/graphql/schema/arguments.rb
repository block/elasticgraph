# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

module ElasticGraph
  class GraphQL
    class Schema
      # A utility module for working with GraphQL schema arguments.
      module Arguments
        # Shared empty hash returned when no arguments are present.
        EMPTY_HASH = begin
          empty = {} # : ::Hash[::String, untyped]
          empty.freeze
        end

        # Precomputed metadata for a single GraphQL argument definition, linking directly
        # to the nested argument-info hash when the argument's unwrapped type is an input object.
        #
        # @private
        ArgInfo = ::Data.define(:name, :next_owner_name, :next_arg_infos)

        # Builds an immutable, frozen map from each GraphQL field or input object type in
        # `graphql_types` to its `{ keyword => ArgInfo }` lookup hash.
        #
        # Built once at schema boot so request-time argument conversion performs O(1) hash
        # lookups without triggering `graphql-ruby` `Warden` visibility checks, per-call hash
        # allocations, or lock contention across threads.
        #
        # @private
        def self.build_argument_infos_by_owner(graphql_types)
          arg_infos_by_owner = {} # : ::Hash[untyped, ::Hash[::Symbol, ArgInfo]]

          # Pass 1: allocate a placeholder hash for every owner that can have arguments so
          # cyclic input objects (e.g. `and: [WidgetFilterInput!]`) can link directly to
          # each other in Pass 2. Owners with no arguments share `EMPTY_HASH`.
          __skip__ = graphql_types.each do |type|
            if type.respond_to?(:all_argument_definitions)
              arg_infos_by_owner[type] = {}
            elsif type.respond_to?(:all_field_definitions)
              type.all_field_definitions.each do |field|
                arg_infos_by_owner[field] = field.all_argument_definitions.empty? ? EMPTY_HASH : {}
              end
            end
          end

          # Pass 2: populate each non-empty owner's `{ keyword => ArgInfo }` map.
          __skip__ = arg_infos_by_owner.each do |owner, arg_infos|
            next if arg_infos.equal?(EMPTY_HASH)

            owner.all_argument_definitions.each do |arg_defn|
              next_owner = arg_defn.type.unwrap
              arg_infos[arg_defn.keyword] = ArgInfo.new(
                name: arg_defn.name,
                next_owner_name: next_owner.graphql_name,
                next_arg_infos: arg_infos_by_owner[next_owner]
              )
            end
          end

          # Pass 3: freeze all nested hashes and the outer index for lock-free thread safety.
          arg_infos_by_owner.each_value(&:freeze)
          arg_infos_by_owner.freeze
        end

        # A utility method to convert the given `args_value` to its schema form using a
        # precomputed `{ keyword => ArgInfo }` hash built by {.build_argument_infos_by_owner}.
        #
        # The schema form is the casing of the arguments according to the GraphQL schema
        # definition. For example, consider:
        #
        #   type Query {
        #     widgets(orderBy: [WidgetSort!]): [Widget!]!
        #   }
        #
        # The GraphQL gem converts all arguments to Ruby keyword args style (symbolized,
        # snake_case keys) before passing them to resolvers, but ElasticGraph supports whatever
        # casing the schema developer chooses. This method converts an args hash back to its
        # schema form (string keys matching the GraphQL schema definition).
        #
        # Example:
        #
        #   to_schema_form({ order_by: ["size"] }, "widgets", widgets_arg_infos)
        #     # => { "orderBy" => ["size"] }
        #
        # @private
        def self.to_schema_form(args_value, owner_name, arg_infos)
          __skip__ = case args_value
          when ::Hash, ::GraphQL::Schema::InputObject
            return EMPTY_HASH if args_value.empty?

            accumulator = {}
            args_value.each do |key, value|
              arg_info = arg_infos.fetch(key) do
                raise Errors::SchemaError, "Cannot find an argument definition for #{key.inspect} on `#{owner_name}`"
              end

              next_arg_infos = arg_info.next_arg_infos
              accumulator[arg_info.name] =
                if next_arg_infos && !value.nil?
                  to_schema_form(value, arg_info.next_owner_name, next_arg_infos)
                else
                  value
                end
            end
            accumulator
          when ::Array
            args_value.map { |arg_value| to_schema_form(arg_value, owner_name, arg_infos) }
          else
            args_value
          end
        end
      end
    end
  end
end
