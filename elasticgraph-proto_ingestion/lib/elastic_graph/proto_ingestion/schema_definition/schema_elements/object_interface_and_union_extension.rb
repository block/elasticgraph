# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/errors"
require "elastic_graph/proto_ingestion/proto_conversions"
require "elastic_graph/proto_ingestion/runtime_metadata/type"
require "elastic_graph/proto_ingestion/schema_definition/schema_elements/proto_documentation"
require "elastic_graph/support/casing"

module ElasticGraph
  module ProtoIngestion
    module SchemaDefinition
      module SchemaElements
        # Extends object/interface/union types with proto field type conversion.
        module ObjectInterfaceAndUnionExtension
          # Renders this type's protobuf message definition.
          #
          # @return [String]
          def to_proto(schema, package_name)
            render_proto_message(schema, proto_name, package_name)
          end

          # Returns the schema types referenced by this definition.
          #
          # @return [Array]
          def referenced_proto_types
            if abstract?
              abstract_type = _ = self
              abstract_type.recursively_resolve_subtypes
            else
              proto_fields.map do |_, field|
                _ = field.type.fully_unwrapped.resolved
              end
            end
          end

          # Returns a type reference's list depth and fully unwrapped base type.
          #
          # @return [Array]
          def self.list_depth_and_base_type(type_ref)
            list_depth = 0
            current = type_ref.unwrap_non_null

            while current.list?
              list_depth += 1
              current = current.unwrap_list.unwrap_non_null
            end

            [list_depth, current]
          end

          # Returns metadata for fields whose index name differs from their public name, or whose
          # scalar has ingestion rules beyond its protobuf wire type. Abstract types have no fields.
          #
          # @return [RuntimeMetadata::Type]
          def proto_ingestion_metadata
            return RuntimeMetadata::Type.new(fields_by_name: {}, non_standard_enum_values_by_name: {}, scalar: nil, validator_ref: nil) if abstract?

            fields_by_name = proto_fields.filter_map do |schema_field, field|
              base_type = _ = ObjectInterfaceAndUnionExtension.list_depth_and_base_type(field.type).last.resolved
              scalar = base_type.proto_ingestion_metadata.scalar if base_type.is_a?(ScalarTypeExtension)
              name_in_index = field.name_in_index unless field.name_in_index == schema_field.name
              next unless name_in_index || scalar

              [schema_field.name, RuntimeMetadata::Field.new(name_in_index: name_in_index, type: scalar ? base_type.name : nil)]
            end.to_h

            RuntimeMetadata::Type.new(fields_by_name: fields_by_name, non_standard_enum_values_by_name: {}, scalar: nil, validator_ref: nil)
          end

          # Returns this type's name in protobuf schemas.
          #
          # @return [String]
          def proto_name
            name
          end

          # Returns the fully qualified name used to reference this message from protobuf fields.
          #
          # @return [String]
          def proto_type_reference(package_name)
            ".#{package_name}.#{proto_name}"
          end

          # Messages render their own protobuf definition, so they never require an import.
          #
          # @return [nil]
          def protobuf_import
            nil
          end

          # Messages carry their documentation on the message definition itself, so fields of this
          # type get no format comment. Only scalar types document a format.
          #
          # @return [nil]
          def protobuf_field_comment
            nil
          end

          private

          def render_proto_message(schema, message_name, package_name)
            return render_proto_oneof(schema, message_name, package_name) if abstract?

            fields = proto_fields
            active_field_names = fields.map { |schema_field, _| schema_field.name }
            documentation = ProtoDocumentation.comment_lines_for(doc_comment).map { |line| "#{line}\n" }.join
            field_definitions = fields.map do |schema_field, field|
              repeated, field_type, field_comment = proto_field_type_for(
                field.type,
                package_name: package_name,
                context_field_name: schema_field.name
              )
              list_depth, base_type = ObjectInterfaceAndUnionExtension.list_depth_and_base_type(field.type)
              proto_base_type = _ = base_type.resolved
              field_number = schema.field_number_for(
                message_name: message_name,
                type_name: name,
                public_field_name: schema_field.name,
                proto_type: proto_base_type.proto_type_reference(package_name),
                list_depth: list_depth
              )
              label = schema.field_label_prefix(repeated: repeated)
              line = "  #{label}#{field_type} #{schema_field.name} = #{field_number};"
              comment_lines = field_comment_lines_for(schema_field.doc_comment, field_comment)

              [*comment_lines, line].join("\n")
            end
            schema.reserved_field_numbers_for(message_name, active_field_names).each do |field_name, field_number|
              field_definitions << "  reserved #{field_number}; // Previously used by #{field_name}."
            end

            body_sections = [ProtoDocumentation.join_definitions(field_definitions), *proto_list_wrapper_definitions(package_name)]
            <<~PROTO.chomp
              #{documentation}message #{message_name} {
              #{body_sections.join("\n\n")}
              }
            PROTO
          end

          def render_proto_oneof(schema, message_name, package_name)
            # @type var abstract_type: ::ElasticGraph::SchemaDefinition::Mixins::HasSubtypes
            abstract_type = _ = self
            documentation = ProtoDocumentation.comment_lines_for(doc_comment).map { |line| "#{line}\n" }.join
            active_field_names = [] # : ::Array[::String]
            alternatives = abstract_type.recursively_resolve_subtypes.map do |subtype|
              proto_subtype = _ = subtype
              field_name = Support::Casing.to_upper_snake(proto_subtype.proto_name).downcase
              active_field_names << field_name
              field_number = schema.field_number_for(
                message_name: message_name,
                type_name: name,
                public_field_name: field_name,
                proto_type: proto_subtype.proto_type_reference(package_name),
                list_depth: 0
              )
              "    #{proto_subtype.proto_type_reference(package_name)} #{field_name} = #{field_number};"
            end
            body_lines = ["  oneof #{ProtoConversions::ABSTRACT_TYPE_ONEOF_NAME} {", *alternatives, "  }"]
            schema.reserved_field_numbers_for(message_name, active_field_names).each do |field_name, field_number|
              body_lines << "  reserved #{field_number}; // Previously used by #{field_name}."
            end

            <<~PROTO.chomp
              #{documentation}message #{message_name} {
              #{body_lines.join("\n")}
              }
            PROTO
          end

          def proto_fields
            @proto_fields ||= begin
              unless schema_def_state.user_definition_complete
                raise Errors::SchemaError, "Cannot access `proto_fields` until the schema definition is complete."
              end

              indexing_fields_by_name_in_index.values.filter_map do |schema_field|
                next if schema_field.name == "__typename"

                indexing_field = schema_field.to_indexing_field # : ElasticGraph::SchemaDefinition::Indexing::Field
                [schema_field, indexing_field] # : [::ElasticGraph::SchemaDefinition::SchemaElements::Field, ::ElasticGraph::SchemaDefinition::Indexing::Field]
              end
            end
          end

          # Renders a field's documentation and its type's format comment as the `//` lines that go
          # above the field. Proto compilers attach these leading comments to the code they generate
          # for the field, whereas a trailing comment on the field line is usually discarded.
          def field_comment_lines_for(doc_comment, field_comment)
            doc_lines = ProtoDocumentation.comment_lines_for(doc_comment, indent: "  ")
            return doc_lines unless field_comment

            format_lines = ProtoDocumentation.comment_lines_for(field_comment, indent: "  ")
            return format_lines if doc_lines.empty?

            doc_lines + ["  //"] + format_lines
          end

          def proto_list_wrapper_name(field_name, level, list_depth)
            suffix = (list_depth == 2) ? "" : level
            "#{Support::Casing.to_title(field_name)}List#{suffix}"
          end

          def proto_list_wrapper_definitions(package_name)
            proto_fields.flat_map do |schema_field, field|
              depth, base_type = ObjectInterfaceAndUnionExtension.list_depth_and_base_type(field.type)
              (1...depth).map do |level|
                proto_base_type = _ = base_type.resolved
                element_type = if level == depth - 1
                  proto_base_type.proto_type_reference(package_name)
                else
                  ".#{package_name}.#{proto_name}.#{proto_list_wrapper_name(schema_field.name, level + 1, depth)}"
                end
                [
                  "  message #{proto_list_wrapper_name(schema_field.name, level, depth)} {",
                  "    repeated #{element_type} #{ProtoConversions::LIST_WRAPPER_VALUES_FIELD_NAME} = 1;",
                  "  }"
                ].join("\n")
              end
            end
          end

          def proto_field_type_for(type_ref, package_name:, context_field_name:)
            list_depth, base_type_ref = ObjectInterfaceAndUnionExtension.list_depth_and_base_type(type_ref)

            proto_type = _ = base_type_ref.resolved
            field_type = if list_depth > 1
              ".#{package_name}.#{proto_name}.#{proto_list_wrapper_name(context_field_name, 1, list_depth)}"
            else
              proto_type.proto_type_reference(package_name)
            end
            [list_depth >= 1, field_type, proto_type.protobuf_field_comment]
          end
        end
      end
    end
  end
end
