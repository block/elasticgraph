# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "elastic_graph/indexer/event"
require "elastic_graph/proto_ingestion/descriptors"
require "elastic_graph/proto_ingestion/record_preparer"
require "elastic_graph/proto_ingestion/runtime_metadata/schema"
require "elastic_graph/spec_support/proto_publisher"

module ElasticGraph
  module ProtoIngestion
    RSpec.describe RecordPreparer do
      # Repeated fields have no presence, so they are prepared even when a record leaves them empty.
      let(:empty_lists) { {"states" => [], "attachments" => [], "private_shapes" => [], "grid" => []} }

      # Defining the schema dominates each example's run time, and examples only read it, so we define it once.
      before(:context) do
        @schema_artifacts = define_preparation_schema
        @publisher = SpecSupport::ProtoPublisher.new(@schema_artifacts)
      end

      let(:preparer) { build_preparer(@schema_artifacts) }

      it "omits singular fields that the record leaves unset" do
        expect(prepare(native_record)).to eq(empty_lists)
      end

      it "keeps singular fields that the record explicitly sets to their default values" do
        native = native_record({"name" => "", "active" => false, "quantity" => 0})

        expect(prepare(native)).to eq(empty_lists.merge("private_name" => "", "active" => false, "quantity" => 0))
      end

      [["large", -2**63], ["large", 2**63 - 1], ["visits", -(2**53 - 1)], ["visits", 2**53 - 1]].each do |field, value|
        it "preserves the exact `#{field}` value #{value}" do
          expect(prepare(native_record({field => value}))).to eq(empty_lists.merge(field => value))
        end
      end

      it "prepares nested objects" do
        native = native_record({"attachments" => [{"label" => "sample"}]})

        expect(prepare(native)).to eq(empty_lists.merge("attachments" => [{"label" => "sample"}]))
      end

      it "prepares nested lists, including empty inner lists" do
        native = native_record({"grid" => [[[0, 2], []], []]})

        expect(prepare(native)).to eq(empty_lists.merge("grid" => [[[0, 2], []], []]))
      end

      # Each of these depends on a descriptor convention of the schema generator that the shared schema does not exercise:
      # list wrappers around objects and abstract types, presence methods for camelCase names, and a concrete type
      # field that has the name of the `oneof` that marks an abstract type.
      it "prepares nested lists of objects and abstract types, lists of message scalars, camelCase fields, and a field named `value`" do
        artifacts = define_proto_schema_results do |schema|
          schema.proto_schema_artifacts package_name: "preparation"
          schema.object_type("Box") { |type| type.field "width", "Int" }
          schema.object_type("Ball") { |type| type.field "radius", "Float" }
          schema.union_type("Shape") { |type| type.subtypes "Box", "Ball" }
          schema.object_type("Reading") { |type| type.field "value", "Int" }

          schema.object_type "Event" do |type|
            type.field "id", "ID!"
            type.field "createdAt", "DateTime"
            type.field "times", "[DateTime!]"
            type.field("readingGrid", "[[Reading!]!]") { |field| field.mapping type: "object" }
            type.field("shapeGrid", "[[Shape!]!]") { |field| field.mapping type: "object" }
            type.index "events"
          end
        end
        native = native_record(
          {
            "createdAt" => "2024-02-29T12:34:56.123456789Z",
            "times" => ["2024-02-29T12:34:56Z"],
            "readingGrid" => [[{"value" => 3}], []],
            "shapeGrid" => [[{"__typename" => "Ball", "radius" => 1.5}]]
          },
          type: "Event",
          via: SpecSupport::ProtoPublisher.new(artifacts)
        )
        mapping = {"shapeGrid" => {"properties" => {"__typename" => {"type" => "keyword"}}}}

        expect(prepare(native, type: "Event", mapping: mapping, via: build_preparer(artifacts))).to eq(
          "createdAt" => "2024-02-29T12:34:56.123Z",
          "times" => ["2024-02-29T12:34:56.000Z"],
          "readingGrid" => [[{"value" => 3}], []],
          "shapeGrid" => [[{"__typename" => "Ball", "radius" => 1.5}]]
        )
      end

      it "prepares an abstract-typed field from the fields of its concrete subtype" do
        native = native_record({"shape" => {"__typename" => "Box", "width" => 0}})

        expect(prepare(native)).to eq(empty_lists.merge("shape" => {"private_width" => 0}))
      end

      it "prepares an abstract-typed field that has no concrete subtype set as `nil`" do
        native = native_record do |record|
          record.shape = record.class.descriptor.lookup("shape").subtype.msgclass.new
        end

        expect(prepare(native)).to eq(empty_lists.merge("shape" => nil))
      end

      it "includes `__typename` on a nested object when its mapping has a `keyword` `__typename`" do
        native = native_record({"shape" => {"__typename" => "Box", "width" => 2}})
        mapping = {"shape" => {"properties" => {"__typename" => {"type" => "keyword"}}}}

        expect(prepare(native, mapping: mapping)).to eq(empty_lists.merge("shape" => {"__typename" => "Box", "private_width" => 2}))
      end

      it "includes `__typename` on the objects of a list field whose mapping, under its `name_in_index`, has a `keyword` `__typename`" do
        native = native_record({"shapes" => [{"__typename" => "Box", "width" => 1}, {"__typename" => "RoundSphere", "radius" => 0.5}]})
        mapping = {"private_shapes" => {"properties" => {"__typename" => {"type" => "keyword"}}}}

        expect(prepare(native, mapping: mapping)).to eq(empty_lists.merge("private_shapes" => [
          {"__typename" => "Box", "private_width" => 1},
          {"__typename" => "RoundSphere", "radius" => 0.5}
        ]))
      end

      it "includes the concrete `__typename` on an abstract-typed root record when its mapping has a `keyword` `__typename`" do
        native = native_record({"__typename" => "RoundSphere", "radius" => 0.5}, type: "Shape")

        expect(prepare(native, type: "Shape", mapping: {"__typename" => {"type" => "keyword"}})).to eq(
          "__typename" => "RoundSphere", "radius" => 0.5
        )
      end

      it "omits `__typename` when its mapping is a `constant_keyword`, since the index supplies it" do
        expect(prepare(native_record, mapping: {"__typename" => {"type" => "constant_keyword"}})).to eq(empty_lists)
      end

      it "converts enum values to their GraphQL names" do
        native = native_record({"state" => "onHold", "states" => ["ACTIVE", "onHold"], "kind" => "SPECIAL"})

        expect(prepare(native)).to eq(empty_lists.merge("state" => "onHold", "states" => ["ACTIVE", "onHold"], "kind" => "SPECIAL"))
      end

      # Published records never set the zero value (`nil` is left unset), so this example sets it directly.
      it "prepares the zero (unspecified) enum value as `nil`" do
        native = native_record do |record|
          record.state = :STATE_UNSPECIFIED
          record.states.push(:STATE_UNSPECIFIED)
        end

        expect(prepare(native)).to eq(empty_lists.merge("state" => nil, "states" => [nil]))
      end

      # Truncates (not rounds) sub-millisecond digits, including before 1970, where protobuf stores negative `seconds`.
      [
        ["2024-02-29T12:34:56.123456789Z", "2024-02-29T12:34:56.123Z"],
        ["2024-02-29T12:34:56.999999999Z", "2024-02-29T12:34:56.999Z"],
        ["1969-12-31T23:59:59.999999999Z", "1969-12-31T23:59:59.999Z"]
      ].each do |published, indexed|
        it "formats the `DateTime` value #{published} with millisecond precision as #{indexed}" do
          native = native_record({"at" => published})

          expect(prepare(native)).to eq(empty_lists.merge("at" => indexed))
        end
      end

      it "prepares a `google.protobuf.Timestamp` scalar that lacks `DateTime` indexing preparation from its JSON form" do
        artifacts = define_proto_schema_results do |schema|
          schema.proto_schema_artifacts package_name: "preparation"
          schema.scalar_type("Instant") do |type|
            type.mapping type: "keyword"
            type.protobuf type: "google.protobuf.Timestamp", import: "google/protobuf/timestamp.proto"
          end

          schema.object_type "Event" do |type|
            type.field "id", "ID!"
            type.field "at", "Instant"
            type.index "events"
          end
        end
        native = native_record({"at" => "2024-02-29T12:34:56.123456789Z"}, type: "Event", via: SpecSupport::ProtoPublisher.new(artifacts))

        expect(prepare(native, type: "Event", via: build_preparer(artifacts))).to eq("at" => "2024-02-29T12:34:56.123456789Z")
      end

      it "prepares other external message scalars using their scalar's indexing preparation" do
        native = native_record({"duration" => "30.5s"})

        expect(prepare(native)).to eq(empty_lists.merge("duration" => "30.500s"))
      end

      it "prepares a scalar backed by an imported message, outside both `google.protobuf` and the schema's package, as its JSON form with zero values kept" do
        artifacts = define_proto_schema_results do |schema|
          schema.proto_schema_artifacts package_name: "preparation"
          schema.scalar_type("Coordinates") do |type|
            type.mapping type: "geo_point"
            type.protobuf type: "geo.Coordinates", import: "geo/coordinates.proto"
          end

          schema.object_type "Place" do |type|
            type.field "id", "ID!"
            type.field "location", "Coordinates"
            type.index "places"
          end
        end
        publisher = SpecSupport::ProtoPublisher.new(artifacts, proto_paths: [::File.expand_path("../../../fixtures/proto", __dir__)])
        native = native_record({"location" => {"lat" => 0.0, "lon" => 5.5}}, type: "Place", via: publisher)

        expect(prepare(native, type: "Place", via: build_preparer(artifacts))).to eq("location" => {"lat" => 0.0, "lon" => 5.5})
      end

      it "prepares `DateTime` values overridden to `string` using `DateTime` indexing preparation" do
        artifacts = define_proto_schema_results do |schema|
          schema.proto_schema_artifacts package_name: "preparation"
          schema.on_built_in_types do |type|
            type.protobuf type: "string" if type.name == "DateTime"
          end

          schema.object_type "Event" do |type|
            type.field "id", "ID!"
            type.field "at", "DateTime"
            type.index "events"
          end
        end
        native = native_record({"at" => "2024-02-29T06:34:56.123456789-06:00"}, type: "Event", via: SpecSupport::ProtoPublisher.new(artifacts))

        expect(prepare(native, type: "Event", via: build_preparer(artifacts))).to eq("at" => "2024-02-29T12:34:56.123Z")
      end

      it "prepares `Untyped` values as canonical JSON" do
        native = native_record({"payload" => {"z" => [false, nil, 7], "a" => 1}})

        expect(prepare(native)).to eq(empty_lists.merge("payload" => '{"a":1,"z":[false,null,7]}'))
      end

      it "raises an error when an `Untyped` value is not valid JSON" do
        native = native_record { |record| record.payload = "invalid json" }

        expect { prepare(native) }.to raise_error(::JSON::ParserError)
      end

      it "prepares multiple records of the same and different root types with the same preparer" do
        expect(prepare(native_record({"name" => "first"}))).to eq(empty_lists.merge("private_name" => "first"))
        expect(prepare(native_record({"name" => "second"}))).to eq(empty_lists.merge("private_name" => "second"))
        expect(prepare(native_record({"label" => "other"}, type: "Other"), type: "Other")).to eq("private_label" => "other")
      end

      it "applies the canonical scalar preparation to renamed built-in scalars" do
        artifacts = define_preparation_schema(type_name_overrides: {"Untyped" => "Payload", "LongString" => "BigInt", "DateTime" => "Moment"})
        native = native_record(
          {"payload" => {"answer" => 42}, "large" => 99, "at" => "2024-02-29T12:34:56.123456789Z"},
          via: SpecSupport::ProtoPublisher.new(artifacts)
        )

        expect(prepare(native, via: build_preparer(artifacts))).to eq(
          empty_lists.merge("payload" => '{"answer":42}', "large" => 99, "at" => "2024-02-29T12:34:56.123Z")
        )
      end

      # Publishes `record` through real protobuf encoding and returns the decoded native message. The message
      # is frozen (deeply, by `google-protobuf`), so every example also verifies that preparation does not mutate it.
      def build_preparer(artifacts)
        metadata = RuntimeMetadata::Schema.from_schema_artifacts(artifacts)
        described_class.new(
          metadata: metadata,
          descriptors: Descriptors.new(metadata),
          scalar_types_by_name: artifacts.runtime_metadata.scalar_types_by_name
        )
      end

      def native_record(record = {}, type: "Product", via: @publisher)
        native = via.round_trip(Indexer::Event.new(
          op: "upsert", type: type, id: "p1", version: 1,
          record: record, schema_version: nil, ingestion_format: "proto"
        )).record

        yield native if block_given?
        native.freeze
      end

      def prepare(native, type: "Product", mapping: nil, via: preparer)
        via.prepare_for_index(type, native, mapping)
      end

      def define_preparation_schema(**options)
        define_proto_schema_results(**options) do |schema|
          schema.proto_schema_artifacts package_name: "preparation"
          schema.enum_type("State") { |type| type.values "ACTIVE", "onHold" }
          schema.enum_type("Kind") { |type| type.values "STANDARD", "SPECIAL" }
          schema.scalar_type("Duration") do |type|
            type.mapping type: "keyword"
            type.protobuf type: "google.protobuf.Duration", import: "google/protobuf/duration.proto"
          end

          schema.object_type("Box") do |type|
            type.field "id", "ID!"
            type.field "width", "Int", name_in_index: "private_width"
          end

          schema.object_type("RoundSphere") do |type|
            type.field "id", "ID!"
            type.field "radius", "Float"
          end

          schema.union_type("Shape") do |type|
            type.subtypes "Box", "RoundSphere"
            type.index "shapes"
          end

          schema.object_type("Attachment") { |type| type.field "label", "String" }

          schema.object_type("Other") do |type|
            type.field "id", "ID!"
            type.field "label", "String", name_in_index: "private_label"
            type.index "others"
          end

          schema.object_type "Product" do |type|
            type.field "id", "ID!"
            type.field "name", "String", name_in_index: "private_name"
            type.field "active", "Boolean"
            type.field "quantity", "Int"
            type.field "large", "LongString"
            type.field "visits", "JsonSafeLong"
            type.field "at", "DateTime"
            type.field "duration", "Duration"
            type.field "payload", "Untyped"
            type.field "state", "State"
            type.field "states", "[State!]!"
            type.field "kind", "Kind"
            type.field "shape", "Shape"
            type.field("attachments", "[Attachment]") { |field| field.mapping type: "object" }
            type.field("shapes", "[Shape]", name_in_index: "private_shapes") { |field| field.mapping type: "object" }
            type.field "grid", "[[[Int!]!]!]!"
            type.index "products"
          end
        end
      end
    end
  end
end
