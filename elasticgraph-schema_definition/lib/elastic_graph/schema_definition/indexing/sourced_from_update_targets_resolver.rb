# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/errors"
require "elastic_graph/schema_definition/indexing/nested_update_target_resolver"
require "elastic_graph/schema_definition/indexing/relationship_chain_resolver"
require "elastic_graph/schema_definition/indexing/relationship_resolver"
require "elastic_graph/schema_definition/indexing/resolved_relationship_chain"
require "elastic_graph/schema_definition/indexing/top_level_update_target_resolver"

module ElasticGraph
  module SchemaDefinition
    module Indexing
      # Resolves all `sourced_from` field declarations across the schema into update targets,
      # keyed by the source type name that publishes the events.
      #
      # @private
      class SourcedFromUpdateTargetsResolver
        def initialize(schema_def_state)
          @schema_def_state = schema_def_state
          @subtype_targets = {}
        end

        # Keep the declared sources for formats that publish an abstract wrapper. Concrete events
        # also trigger targets declared against the interfaces and unions they belong to.
        def resolve
          sourced_field_errors = [] # : ::Array[::String]
          relationship_errors = [] # : ::Array[::String]

          type_names_and_update_targets =
            @schema_def_state.object_types_by_name.except(*@schema_def_state.namespace_types_by_name.keys).each_value.flat_map do |object_type|
              resolve_for_type(object_type) do |error_type, error|
                errors = (error_type == :relationship) ? relationship_errors : sourced_field_errors
                errors << error
              end
            end

          raise_if_errors(sourced_field_errors, relationship_errors)

          declared = type_names_and_update_targets
            .group_by(&:first)
            .transform_values { |pairs| pairs.map(&:last) }

          [declared, declared.merge(@subtype_targets) { |_, direct, inherited| direct | inherited }]
        end

        private

        def resolve_for_type(object_type, &error_reporter)
          resolve_top_level_update_targets(object_type, &error_reporter) +
            resolve_nested_update_targets(object_type, &error_reporter)
        end

        # Resolves the update targets for this type's own `sourced_from` fields (the non-nested case): one per
        # relationship that backs `sourced_from` fields, each keyed by the related type that publishes the events.
        def resolve_top_level_update_targets(object_type, &error_reporter)
          # Skip unindexed types: they produce no top-level targets, and resolving `fields_with_sources` on an
          # unindexed apollo `_Entity` union can raise when entity types share a field name across mapping types.
          empty_fields_by_relationship = {} # : ::Hash[::String, ::Array[SchemaElements::Field]]
          sourced_fields_by_relationship_name =
            object_type.own_index_def ? group_sourced_fields_by_relationship_name(object_type) : empty_fields_by_relationship
          defined_relationships = object_type.relationships_by_name.keys

          (defined_relationships | sourced_fields_by_relationship_name.keys).filter_map do |relationship_name|
            empty_fields = [] # : ::Array[SchemaElements::Field]
            sourced_fields = sourced_fields_by_relationship_name.fetch(relationship_name) { empty_fields }
            relationship_resolver = RelationshipResolver.new(
              schema_def_state: @schema_def_state,
              object_type: object_type,
              relationship_name: relationship_name,
              sourced_fields: sourced_fields
            )

            resolved_relationship, relationship_error = relationship_resolver.resolve
            yield :relationship, relationship_error if relationship_error

            if object_type.own_index_def && resolved_relationship && sourced_fields.any?
              resolve_top_level_update_target(object_type, resolved_relationship, sourced_fields, &error_reporter)
            end
          end
        end

        # Resolves the update targets for this type's nested `sourced_from` fields: each `parent_relationship`
        # chain that backs `sourced_from` fields registers its navigation path on the root index and produces a
        # nested update target on the root indexed type.
        def resolve_nested_update_targets(object_type, &error_reporter)
          resolve_sourced_fields_and_chains(object_type, &error_reporter).filter_map do |sourced_fields, resolved_chain|
            resolved_chain.register_on_root_index
            resolve_nested_update_target(object_type, sourced_fields, resolved_chain, &error_reporter)
          end
        end

        def resolve_top_level_update_target(object_type, resolved_relationship, sourced_fields)
          resolve_for_source(resolved_relationship.related_type, sourced_fields) do |source|
            target, errors = TopLevelUpdateTargetResolver.new(
              object_type: object_type,
              resolved_relationship: resolved_relationship.with(related_type: source),
              sourced_fields: sourced_fields,
              field_path_resolver: @schema_def_state.field_path_resolver
            ).resolve
            errors.each { |error| yield :sourced_field, error }
            target
          end
        end

        # Resolve paths on each concrete source: two members can map the same public field to
        # different index names. A union member without the inbound key cannot update this relationship.
        def resolve_for_source(source, sourced_fields)
          target = yield source
          return unless target

          if source.abstract?
            abstract_source = (_ = source) # : Mixins::HasSubtypes
            abstract_source.recursively_resolve_subtypes.uniq.each do |subtype|
              if (concrete_target = resolve_for_subtype(subtype, target, sourced_fields) { yield subtype })
                (@subtype_targets[subtype.name] ||= []) << concrete_target
              end
            end
          end

          [source.name, target]
        end

        # The union exposes fields from all its members. Only register a target when this
        # particular member can identify the document and any embedded list elements.
        def resolve_for_subtype(subtype, target, sourced_fields)
          paths = @schema_def_state.field_path_resolver
          return unless paths.resolve_public_path(subtype, "id") { true }
          return unless (key = paths.resolve_public_path(subtype, target.id_source) { true })

          sourced_fields.each do |field|
            source = field.source # : SchemaElements::FieldSource
            return nil unless paths.resolve_public_path(subtype, source.field_path) { true }
          end

          identifiers = target.sourced_from_nested_params.path_identifier_params.keys.to_h do |name|
            path = paths.resolve_public_path(subtype, name) { true }
            return nil unless path

            [name, SchemaArtifacts::RuntimeMetadata::DynamicParam.new(source_path: path.path_in_index, cardinality: :one)]
          end

          concrete = yield
          return unless concrete
          return if target.routing_value_source && !concrete.routing_value_source
          return if target.rollover_timestamp_value_source && !concrete.rollover_timestamp_value_source

          concrete.with(
            id_source: key.path_in_index,
            sourced_from_nested_params: SchemaArtifacts::RuntimeMetadata::SourcedFromNestedParams.new(
              field_params: concrete.sourced_from_nested_params.field_params,
              path_identifier_params: identifiers
            )
          )
        end

        def group_sourced_fields_by_relationship_name(object_type)
          object_type.fields_with_sources.group_by { |f| (_ = f.source).relationship_name }
        end

        # Resolves every `parent_relationship` chain on this type, surfacing configuration errors. Returns
        # `[sourced_fields, resolved_chain]` for each chain that resolved cleanly *and* backs `sourced_from`
        # fields — the pairings that produce nested update targets.
        def resolve_sourced_fields_and_chains(object_type)
          relationships_with_parent_ref = object_type.relationships_by_name.each_value.select(&:parent_ref)
          empty_results = [] # : ::Array[[::Array[SchemaElements::Field], ResolvedRelationshipChain]]
          return empty_results if relationships_with_parent_ref.empty?

          sourced_fields_by_relationship_name = group_sourced_fields_by_relationship_name(object_type)

          relationships_with_parent_ref.filter_map do |relationship|
            # Resolve every chain (even those backing no `sourced_from` field) so configuration errors surface.
            resolved_chain, chain_errors = relationship_chain_resolver.resolve(relationship)
            chain_errors.each { |error| yield :sourced_field, error }
            next unless resolved_chain

            # Only chains backing `sourced_from` fields produce a target; pure links carry no nested data.
            sourced_fields = sourced_fields_by_relationship_name[relationship.name]
            [sourced_fields, resolved_chain] if sourced_fields
          end
        end

        # A single resolver shared across all object types so its per-parent-type field cache survives the
        # whole resolve pass — parent types recur across chains from different leaf types.
        def relationship_chain_resolver
          @relationship_chain_resolver ||= RelationshipChainResolver.new(schema_def_state: @schema_def_state)
        end

        def resolve_nested_update_target(object_type, sourced_fields, resolved_chain)
          related_type = @schema_def_state.object_types_by_name.fetch(resolved_chain.leaf_relationship.related_type.unwrap_non_null.name)
          resolve_for_source(related_type, sourced_fields) do |source|
            target, errors = NestedUpdateTargetResolver.new(
              object_type: object_type,
              sourced_fields: sourced_fields,
              resolved_chain: resolved_chain,
              field_path_resolver: @schema_def_state.field_path_resolver,
              related_type: source
            ).resolve
            errors.each { |error| yield :sourced_field, error }
            target
          end
        end

        def raise_if_errors(sourced_field_errors, relationship_errors)
          full_errors = [] # : ::Array[::String]

          if sourced_field_errors.any?
            full_errors << "Schema had #{sourced_field_errors.size} error(s) related to `sourced_from` fields:\n\n#{sourced_field_errors.map.with_index(1) { |e, i| "#{i}. #{e}" }.join("\n\n")}"
          end

          if relationship_errors.any?
            full_errors << "Schema had #{relationship_errors.size} error(s) related to relationship fields:\n\n#{relationship_errors.map.with_index(1) { |e, i| "#{i}. #{e}" }.join("\n\n")}"
          end

          unless full_errors.empty?
            raise Errors::SchemaError, full_errors.join("\n\n")
          end
        end
      end
    end
  end
end
