# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/errors"
require "elastic_graph/graphql/schema/arguments"

module ElasticGraph
  class GraphQL
    module Resolvers
      # Provides an adapter to the GraphQL gem by building a resolver implementation hash as documented here:
      #
      # https://graphql-ruby.org/schema/sdl.html
      class GraphQLAdapterBuilder
        def initialize(runtime_metadata:, named_resolvers:, query_adapter:)
          @runtime_metadata = runtime_metadata
          @resolvers_by_name_and_field_config = named_resolvers.transform_values do |resolver_constructor|
            ::Hash.new do |hash, raw_field_config|
              field_config = raw_field_config # : ::Hash[::Symbol, untyped]
              hash[field_config] = resolver_constructor.call(field_config)
            end
          end
          @query_adapter = query_adapter
        end

        def build
          scalar_type_hash
            .merge(object_type_hash)
            .merge({"resolve_type" => _ = ->(supertype, obj, ctx) { resolve_type(supertype, obj, ctx) }})
        end

        private

        def scalar_type_hash
          @runtime_metadata.scalar_types_by_name.transform_values do |scalar_type|
            adapter = (_ = scalar_type.load_coercion_adapter.extension_class) # : SchemaArtifacts::_ScalarCoercionAdapter[untyped, untyped]
            {
              "coerce_input" => ->(value, ctx) { adapter.coerce_input(value, ctx) },
              "coerce_result" => ->(value, ctx) { adapter.coerce_result(value, ctx) }
            }
          end
        end

        def object_type_hash
          @runtime_metadata.object_types_by_name.filter_map do |type_name, type|
            fields_hash = type.graphql_fields_by_name.filter_map do |field_name, field|
              if (configured_resolver = field.resolver)
                resolver = @resolvers_by_name_and_field_config.fetch(configured_resolver.name) do
                  raise Errors::SchemaError, "Resolver `#{configured_resolver.name}` (for `#{type_name}.#{field_name}`) cannot be found."
                end[configured_resolver.config]

                resolver_lambda =
                  if resolver.method(:resolve).parameters.include?([:keyreq, :lookahead])
                    lambda do |object, args, context|
                      if (error = context.matching_lookahead_error)
                        return error
                      end

                      schema_field = context.elastic_graph_schema.field_named(type_name, field_name)

                      # Extract the `:lookahead` extra that we have configured all fields to provide.
                      # See https://graphql-ruby.org/api-doc/1.10.8/GraphQL/Execution/Lookahead.html for more info.
                      # It is not a "real" arg in the schema and breaks `args_to_schema_form` when we call that
                      # so we need to peel it off here.
                      lookahead = args[:lookahead]

                      # Convert args to the form they were defined in the schema, undoing the normalization
                      # the GraphQL gem does to convert them to Ruby keyword args form. When `:lookahead`
                      # is the only entry, skip both `Hash#except` and conversion.
                      schema_args =
                        if args.size == 1 && args.key?(:lookahead)
                          Schema::Arguments::EMPTY_HASH
                        else
                          schema_field.args_to_schema_form(args.except(:lookahead))
                        end

                      result = resolver.resolve(field: schema_field, object: object, args: schema_args, context: context, lookahead: lookahead) do
                        @query_adapter.build_query_from(field: schema_field, args: schema_args, lookahead: lookahead, context: context)
                      end

                      # Give the field a chance to coerce the result before returning it. Initially, this is only used to deal with
                      # enum value overrides (e.g. so that if `DayOfWeek.MONDAY` has been overridden to `DayOfWeek.MON`, we can coerce
                      # a `MONDAY` value being returned by a painless script to `MON`), but this is designed to be general purpose
                      # and we may use it for other coercions in the future.
                      #
                      # Note that coercion of scalar values is handled by the `coerce_result` callback below.
                      schema_field.coerce_result(result)
                    end
                  else
                    lambda do |object, args, context|
                      if (error = context.matching_lookahead_error)
                        return error
                      end

                      schema_field = context.elastic_graph_schema.field_named(type_name, field_name)
                      # Convert args to the form they were defined in the schema, undoing the normalization
                      # the GraphQL gem does to convert them to Ruby keyword args form.
                      schema_args = args.empty? ? Schema::Arguments::EMPTY_HASH : schema_field.args_to_schema_form(args)

                      result = resolver.resolve(field: schema_field, object: object, args: schema_args, context: context)

                      # Give the field a chance to coerce the result before returning it. Initially, this is only used to deal with
                      # enum value overrides (e.g. so that if `DayOfWeek.MONDAY` has been overridden to `DayOfWeek.MON`, we can coerce
                      # a `MONDAY` value being returned by a painless script to `MON`), but this is designed to be general purpose
                      # and we may use it for other coercions in the future.
                      #
                      # Note that coercion of scalar values is handled by the `coerce_result` callback below.
                      schema_field.coerce_result(result)
                    end
                  end

                [field_name, resolver_lambda]
              end
            end.to_h

            unless fields_hash.empty?
              [type_name, fields_hash]
            end
          end.to_h
        end

        # In order to support unions and interfaces, we must implement `resolve_type`.
        def resolve_type(supertype, object, context)
          schema = context.elastic_graph_schema
          # If `__typename` is available, use that to resolve. It will be present on embedded abstract
          # types, and also on root documents indexed in a shared interface/union index.
          # (See `Inventor` in `config/schema/widgets.rb` for an example of an embedded abstract type.)
          if (typename = object["__typename"])
            schema
              .graphql_schema
              .possible_types(supertype, visibility_profile: VISIBILITY_PROFILE)
              .find { |t| t.graphql_name == typename }
          else
            # ...otherwise infer the type based on what index the object came from. This is the case
            # with unions/interfaces of individually indexed types.
            # (See `Part` in `config/schema/widgets.rb` for an example of this kind of type union.)
            # This branch is only reached for individually-indexed types (no `__typename`
            # in the document), so the set always contains exactly one type.
            type = schema.document_types_stored_in(object.index_definition_name).first # : Schema::Type
            type.graphql_type
          end
        end
      end
    end
  end
end
