# Copyright 2024 - 2027 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require_relative "elasticgraph_graphql_acceptance_support"
require "elastic_graph/spec_support/factories"

using ElasticGraph::SpecSupport::HashAsEmbedded

module ElasticGraph
  RSpec.describe "ElasticGraph::GraphQL--search" do
    include_context "ElasticGraph GraphQL acceptance support"

    with_both_casing_forms do
      it "indexes and queries (with filter support) records", :expect_search_routing, :expect_index_exclusions do
        # Index widgets created at different months so that they go to different rollover indices, e.g. widgets_rollover__2019-06 and widgets_rollover__2019-07
        index_records(
          widget1 = build(
            :widget,
            workspace_id: "workspace_1",
            amount_cents: 100,
            options: build(:widget_options, size: "SMALL", color: "BLUE"),
            cost_currency: "USD",
            name: "thing123",
            description: "blue widget small",
            created_at: "2019-06-02T06:00:00.000Z",
            created_at_time_of_day: "06:00:00",
            tags: ["abc", "def"],
            fees: [{currency: "USD", amount_cents: 15}, {currency: "CAD", amount_cents: 30}]
          ),
          widget2 = build(
            :widget,
            workspace_id: "ignored_workspace_2",
            amount_cents: 200,
            options: build(:widget_options, size: "SMALL", color: "RED"),
            cost_currency: "USD",
            name: "thing234",
            description: "red widget small",
            created_at: "2019-07-02T12:00:00.000Z",
            created_at_time_of_day: "12:00:00.1",
            tags: ["ghi", "jkl"],
            fees: [{currency: "USD", amount_cents: 25}, {currency: "CAD", amount_cents: 40}]
          ),
          widget3 = build(
            :widget,
            workspace_id: "workspace_3",
            amount_cents: 300,
            cost_currency: "USD",
            name: nil, # expected to be nil by some queries below
            description: "red widget medium",
            options: build(:widget_options, size: "MEDIUM", color: "RED"),
            created_at: "2019-08-02T18:00:00.000Z",
            created_at_time_of_day: "18:00:00.123",
            tags: ["mno", "pqr"],
            fees: [{currency: "USD", amount_cents: 35}, {currency: "CAD", amount_cents: 50}]
          )
        )

        unfiltered_widget_currencies = list_widget_currencies(widget_names_args: {first: 1})
        expect(unfiltered_widget_currencies).to match([{
          "id" => "USD",
          case_correctly("widget_names") => {
            case_correctly("page_info") => {
              case_correctly("end_cursor") => /\w+/,
              case_correctly("start_cursor") => /\w+/,
              case_correctly("has_next_page") => true,
              case_correctly("has_previous_page") => false
            },
            case_correctly("total_edge_count") => 2,
            "edges" => [
              {"node" => "thing123", "cursor" => /\w+/}
            ]
          },
          case_correctly("widget_options") => {
            "colors" => [enum_value("BLUE"), enum_value("RED")],
            "sizes" => [enum_value("MEDIUM"), enum_value("SMALL")]
          },
          case_correctly("widget_tags") => ["abc", "def", "ghi", "jkl", "mno", "pqr"],
          case_correctly("widget_fee_currencies") => ["CAD", "USD"]
        }])

        unfiltered_widget_currencies = list_widget_currencies(widget_names_args: {
          first: 1,
          after: unfiltered_widget_currencies.dig(0, case_correctly("widget_names"), case_correctly("page_info"), case_correctly("end_cursor"))
        })
        expect(unfiltered_widget_currencies).to match([{
          "id" => "USD",
          case_correctly("widget_names") => {
            case_correctly("page_info") => {
              case_correctly("end_cursor") => /\w+/,
              case_correctly("start_cursor") => /\w+/,
              case_correctly("has_next_page") => false,
              case_correctly("has_previous_page") => true
            },
            case_correctly("total_edge_count") => 2,
            "edges" => [
              {"node" => "thing234", "cursor" => /\w+/}
            ]
          },
          case_correctly("widget_options") => {
            "colors" => [enum_value("BLUE"), enum_value("RED")],
            "sizes" => [enum_value("MEDIUM"), enum_value("SMALL")]
          },
          case_correctly("widget_tags") => ["abc", "def", "ghi", "jkl", "mno", "pqr"],
          case_correctly("widget_fee_currencies") => ["CAD", "USD"]
        }])

        # Demonstrate that a broken cursor on an array-backed connection is rejected, just like it
        # is on a datastore-backed connection.
        broken_cursor = "not-a-cursor"
        expect {
          response = list_widget_currencies(widget_names_args: {first: 1, after: broken_cursor}, expect_errors: true)
          expect(response["errors"]).to contain_exactly(a_hash_including("message" => "`#{broken_cursor}` is an invalid cursor."))
        }.to log_warning a_string_including("`#{broken_cursor}` is an invalid cursor.")

        unfiltered_widget_currencies = list_widget_currencies
        expect(unfiltered_widget_currencies).to match([{
          "id" => "USD",
          case_correctly("widget_names") => {
            case_correctly("page_info") => {
              case_correctly("end_cursor") => /\w+/,
              case_correctly("start_cursor") => /\w+/,
              case_correctly("has_next_page") => false,
              case_correctly("has_previous_page") => false
            },
            case_correctly("total_edge_count") => 2,
            "edges" => [
              {"node" => "thing123", "cursor" => /\w+/},
              {"node" => "thing234", "cursor" => /\w+/}
            ]
          },
          case_correctly("widget_options") => {
            "colors" => [enum_value("BLUE"), enum_value("RED")],
            "sizes" => [enum_value("MEDIUM"), enum_value("SMALL")]
          },
          case_correctly("widget_tags") => ["abc", "def", "ghi", "jkl", "mno", "pqr"],
          case_correctly("widget_fee_currencies") => ["CAD", "USD"]
        }])

        expect(list_widget_currencies(filter: {id: {equal_to_any_of: ["USD"]}})).to eq(unfiltered_widget_currencies)
        expect_to_have_routed_to_shards_with("main", ["widget_currencies_rollover__*", nil])

        expect(list_widget_currencies(filter: {primary_continent: {equal_to_any_of: ["North America"]}})).to eq(unfiltered_widget_currencies)
        expect_to_have_routed_to_shards_with("main", ["widget_currencies_rollover__*", "North America"])

        options_any_of_filter = [
          {size: {equal_to_any_of: [enum_value(:MEDIUM)]}},
          {
            size: {equal_to_any_of: [enum_value(:SMALL)]},
            color: {equal_to_any_of: [enum_value(:BLUE)]}
          }
        ]
        widgets = list_widgets_with(<<~EOS, order_by: [:amount_cents_ASC], filter: {options: {any_of: options_any_of_filter}})
          #{case_correctly("amount_cents")}
          tags
          fees {
            currency
            #{case_correctly("amount_cents")}
          }
        EOS

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents, :tags, :fees),
          string_hash_of(widget3, :id, :amount_cents, :tags, :fees)
        ])

        widgets = list_widgets_with(<<~EOS, order_by: [:amount_cents_ASC], filter: {options: {not: {not: {any_of: options_any_of_filter}}}})
          #{case_correctly("amount_cents")}
          tags
          fees {
            currency
            #{case_correctly("amount_cents")}
          }
        EOS

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents, :tags, :fees),
          string_hash_of(widget3, :id, :amount_cents, :tags, :fees)
        ])

        widgets = list_widgets_with(:amount_cents,
          filter: {id: {equal_to_any_of: [widget1.fetch(:id), widget2.fetch(:id), "", " ", "\n"]}}, # empty strings should be ignored.
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents)
        ])

        widgets = list_widgets_with(:amount_cents,
          filter: {amount_cents: {gt: 150}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        widgets = list_widgets_with(:amount_cents,
          filter: {name: {contains: {any_substring_of: ["NG1", "other"], all_substrings_of: ["ing"]}}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to be_empty

        widgets = list_widgets_with(:amount_cents,
          filter: {name: {contains: {any_substring_of: ["NG1", "other"], all_substrings_of: ["ing"], ignore_case: false}}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to be_empty

        widgets = list_widgets_with(:amount_cents,
          filter: {name: {contains: {any_substring_of: ["NG1", "other"], all_substrings_of: ["ing"], ignore_case: true}}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents)
        ])

        widgets = list_widgets_with(:amount_cents,
          filter: {name: {starts_with: {any_prefix_of: ["THING1", "other"]}}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to be_empty

        widgets = list_widgets_with(:amount_cents,
          filter: {name: {starts_with: {any_prefix_of: ["THING1", "other"], ignore_case: false}}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to be_empty

        widgets = list_widgets_with(:amount_cents,
          filter: {name: {starts_with: {any_prefix_of: ["THING1", "other"], ignore_case: true}}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents)
        ])

        # Verify that we can fetch, filter and sort by a graphql-only field which is an alias for a child field.
        # (`Widget.size` is an alias for the indexed `Widget.options.size` field).
        widgets = list_widgets_with(:size, order_by: [:size_DESC, :amount_cents_ASC])
        expect(widgets).to match([
          {"id" => widget1.fetch(:id), "size" => enum_value("SMALL")},
          {"id" => widget2.fetch(:id), "size" => enum_value("SMALL")},
          {"id" => widget3.fetch(:id), "size" => enum_value("MEDIUM")}
        ])
        widgets = list_widgets_with(:size, order_by: [:size_ASC, :amount_cents_ASC])
        expect(widgets).to match([
          {"id" => widget3.fetch(:id), "size" => enum_value("MEDIUM")},
          {"id" => widget1.fetch(:id), "size" => enum_value("SMALL")},
          {"id" => widget2.fetch(:id), "size" => enum_value("SMALL")}
        ])
        widgets = list_widgets_with(:size, filter: {size: {equal_to_any_of: [enum_value(:MEDIUM)]}})
        expect(widgets).to match([{"id" => widget3.fetch(:id), "size" => enum_value("MEDIUM")}])

        # Verify that we can order by a nullable field and paginate over it.
        widgets, page_info = list_widgets_and_page_info_with(:name, order_by: [:name_ASC], first: 1)
        expect(widgets).to match([{"id" => widget3.fetch(:id), "name" => nil}]) # nil sorts first
        widgets, page_info = list_widgets_and_page_info_with(:name, order_by: [:name_ASC], first: 1, after: page_info.dig(case_correctly("end_cursor")))
        expect(widgets).to match([string_hash_of(widget1, :id, :name)])
        widgets, page_info = list_widgets_and_page_info_with(:name, order_by: [:name_ASC], first: 1, after: page_info.dig(case_correctly("end_cursor")))
        expect(widgets).to match([string_hash_of(widget2, :id, :name)])
        expect(page_info).to include(case_correctly("has_next_page") => false)

        # Verify we can use the `not` filter operator correctly
        widgets = list_widgets_with(:amount_cents,
          filter: {options: {not: {color: {equal_to_any_of: [enum_value(:BLUE)]}}}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Verify we can use the `not` filter operator correctly
        widgets = list_widgets_with(:amount_cents,
          filter: {options: {not: {not: {color: {equal_to_any_of: [enum_value(:BLUE)]}}}}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents)
        ])

        widgets = list_widgets_with(:amount_cents,
          filter: {options: {not: {color: {equal_to_any_of: [nil]}}}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        widgets = list_widgets_with(:amount_cents,
          filter: {not: {amount_cents: {gt: 150}}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents)
        ])

        # Verify that we can filter on `DateTime` fields (and that `nil` DateTime filter values are treated as `true`)
        widgets = list_widgets_with(:created_at,
          filter: {created_at: {gte: "2019-07-02T12:00:00Z", lt: nil}},
          order_by: [:created_at_ASC])
        expect_to_have_excluded_indices("main", [index_definition_name_for("widgets_rollover__before_2019")])

        expect(widgets).to match([
          string_hash_of(widget2, :id, :created_at),
          string_hash_of(widget3, :id, :created_at)
        ])

        # Verify the boundaries of `DateTime` field filtering.
        widgets = list_widgets_with(:created_at,
          filter: {created_at: {gte: "0001-01-01T00:00:00Z", lt: "9999-12-31T23:59:59.999Z"}},
          order_by: [:created_at_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :created_at),
          string_hash_of(widget2, :id, :created_at),
          string_hash_of(widget3, :id, :created_at)
        ])

        expected_msg = "DateTime: must be formatted as an ISO8601 DateTime string with a 4 digit year"
        expect {
          error = query_widgets_with(:created_at,
            filter: {created_at: {lt: "10000-01-01T00:00:00Z"}},
            allow_errors: true).dig("errors", 0, "message")
          expect(error).to include(expected_msg)
        }.to log_warning(a_string_including(expected_msg))

        # Verify that we can filter on `DateTime` time-of-day
        widgets = list_widgets_with(:created_at,
          filter: {created_at: {time_of_day: {gte: "02:00:00", lt: "13:00:00", time_zone: "America/Los_Angeles"}}},
          order_by: [:created_at_ASC])
        expect(widgets).to match([
          string_hash_of(widget2, :id, created_at: "2019-07-02T12:00:00.000Z"), # 2 am Pacific
          string_hash_of(widget3, :id, created_at: "2019-08-02T18:00:00.000Z") # 10 am Pacific
        ])

        # Demonstrate that `time_of_day.time_zone` defaults to UTC when not provided.
        widgets = list_widgets_with(:created_at,
          filter: {created_at: {time_of_day: {gte: "02:00:00", lt: "13:00:00"}}},
          order_by: [:created_at_ASC])
        expect(widgets).to match([
          string_hash_of(widget1, :id, created_at: "2019-06-02T06:00:00.000Z"),
          string_hash_of(widget2, :id, created_at: "2019-07-02T12:00:00.000Z")
        ])

        # Verify that we can filter on `Date` fields (and that `nil` Date filter values are treated as `true`)
        widgets = list_widgets_with(:created_on,
          filter: {created_on: {lte: "2019-07-02", gte: nil}},
          order_by: [:created_on_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :created_on),
          string_hash_of(widget2, :id, :created_on)
        ])

        # Verify that a datetime filter that excludes all possible records returns nothing (and avoids
        # querying the datastore entirely, since it is not needed).
        expect {
          widgets = list_widgets_with(:created_at,
            # Make an empty time set with our `created_at` filter that can't match any widgets.
            filter: {created_at: {gte: "2019-07-02T12:00:00Z", lt: "2019-07-02T12:00:00Z"}},
            order_by: [:created_at_ASC])
          expect(widgets).to eq []
        }.to make_no_datastore_calls("main")

        # Verify that a filter on the shard routing field that excludes all possible values returns
        # nothing (and avoids querying the datastore entirely, since it is not needed).
        expect {
          widgets = list_widgets_with(:created_at,
            filter: {workspace_id: {equal_to_any_of: []}},
            order_by: [:created_at_ASC])
          expect(widgets).to eq []
        }.to make_no_datastore_calls("main")

        # Verify that we can filter on `LocalTime` fields
        widgets = list_widgets_with(:created_at_time_of_day,
          filter: {created_at_time_of_day: {gte: "10:00:00"}},
          order_by: [:created_at_time_of_day_ASC])
        expect(widgets).to match([
          string_hash_of(widget2, :id, :created_at_time_of_day),
          string_hash_of(widget3, :id, :created_at_time_of_day)
        ])

        widgets = list_widgets_with(:created_at_time_of_day,
          filter: {created_at_time_of_day: {gt: "05:00:00", lt: "15:00:00"}},
          order_by: [:created_at_time_of_day_ASC])
        expect(widgets).to match([
          string_hash_of(widget1, :id, :created_at_time_of_day),
          string_hash_of(widget2, :id, :created_at_time_of_day)
        ])

        # Demonstrate that filter field name translation works (`amount_cents2`
        # is a GraphQL alias for the `amount_cents` field in the index).
        widgets = list_widgets_with(:amount_cents2,
          filter: {amount_cents2: {gt: 150}},
          order_by: [:amount_cents2_ASC])

        expect(widgets).to match([
          string_hash_of(widget2, :id, amount_cents2: widget2.fetch(case_correctly("amount_cents").to_sym)),
          string_hash_of(widget3, :id, amount_cents2: widget3.fetch(case_correctly("amount_cents").to_sym))
        ])

        widgets = list_widgets_with(:amount_cents, order_by: [:cost_amount_cents_DESC])

        expect(widgets).to match([
          string_hash_of(widget3, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget1, :id, :amount_cents)
        ])

        # Test `equal_to_any_of` with only `[nil]`
        widgets = list_widgets_with(:amount_cents,
          filter: {name: {equal_to_any_of: [nil]}})

        expect(widgets).to match([
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Test `equal_to_any_of` with only `[nil]` in an `any_of`
        widgets = list_widgets_with(:amount_cents,
          filter: {any_of: [name: {equal_to_any_of: [nil]}]})

        expect(widgets).to match([
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Test `not: {any_of: []}` results in all matching documents
        widgets = list_widgets_with(:amount_cents,
          filter: {not: {any_of: []}})

        expect(widgets).to match([
          string_hash_of(widget3, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget1, :id, :amount_cents)
        ])

        # Test `not: {not: {any_of: []}}` results in no matching documents
        widgets = list_widgets_with(:amount_cents,
          filter: {not: {not: {any_of: []}}})

        expect(widgets).to match([])

        # Test `not: {any_of: [emptyPredicate]}` results in no matching documents
        widgets = list_widgets_with(:amount_cents,
          filter: {not: {any_of: [{name: {equal_to_any_of: nil}}]}})

        expect(widgets).to eq []

        # Test `not: {any_of: [emptyPredicate, nonEmptyPredicate]}` results in no matching documents
        widgets = list_widgets_with(:amount_cents,
          filter: {not: {any_of: [{name: {equal_to_any_of: nil}}, {amount_cents: {gt: 150}}]}})

        expect(widgets).to eq []

        # Test `equal_to_any_of` with `[nil, other_value]`
        widgets = list_widgets_with(:amount_cents,
          filter: {name: {equal_to_any_of: [nil, "thing234", "", " ", "\n"]}}, # empty strings should be ignored.
          order_by: [:amount_cents_DESC])

        expect(widgets).to match([
          string_hash_of(widget3, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents)
        ])

        # Test `not` with `equal_to_any_of` with only `[nil]`
        widgets = list_widgets_with(:amount_cents,
          filter: {not: {name: {equal_to_any_of: [nil]}}},
          order_by: [:amount_cents_DESC])

        expect(widgets).to match([
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget1, :id, :amount_cents)
        ])

        # Test `not` with `equal_to_any_of` with `[nil, other_value]`
        widgets = list_widgets_with(:amount_cents,
          filter: {not: {name: {equal_to_any_of: [nil, "thing123"]}}})

        expect(widgets).to match([
          string_hash_of(widget2, :id, :amount_cents)
        ])

        # Test that a filter param set to 'nil' is accepted, and is treated
        # the same as that filter param being omitted.
        widgets = list_widgets_with(:amount_cents,
          filter: {id: {equal_to_any_of: nil}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget1, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # The negation of an empty predicate is an always false filter. `{not: {equal_to_any_of: nil}}`
        # evaluates to `{not: {true}}`, therefore the filter will match no documents.
        widgets = list_widgets_with(:amount_cents,
          filter: {id: {not: {equal_to_any_of: nil}}},
          order_by: [:amount_cents_ASC])

        expect(widgets).to match []

        # Test that sorting by the same field twice in different directions doesn't fail.
        # (The extra sort should be effectively ignored).
        widgets = list_widgets_with(:amount_cents, order_by: [:amount_cents_DESC, :amount_cents_ASC])

        expect(widgets).to match([
          string_hash_of(widget3, :id, :amount_cents),
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget1, :id, :amount_cents)
        ])

        widgets = list_widgets_via_widgets_or_addresses(filter: {id: {equal_to_any_of: [widget1.fetch(:id)]}})
        expect(widgets).to contain_exactly({"id" => widget1.fetch(:id)})

        widgets = list_widgets_via_widgets_or_addresses(filter: {id: {not: {equal_to_any_of: [widget1.fetch(:id)]}}})
        expect(widgets).to contain_exactly({"id" => widget2.fetch(:id)}, {"id" => widget3.fetch(:id)})

        # Test that we can query for widgets with ignored routing values
        widgets = list_widgets_with(:workspace_id,
          filter: {"workspace_id" => {"equal_to_any_of" => ["workspace_1", "ignored_workspace_2"]}},
          order_by: [:amount_cents_ASC])
        expect(widgets).to match([
          string_hash_of(widget1, :id, :workspace_id),
          string_hash_of(widget2, :id, :workspace_id)
        ])

        widgets = list_widgets_with(:workspace_id,
          filter: {"workspace_id" => {"not" => {"equal_to_any_of" => ["workspace_1", "ignored_workspace_2"]}}},
          order_by: [:amount_cents_ASC])
        expect(widgets).to match([
          string_hash_of(widget3, :id, :workspace_id)
        ])

        widgets = list_widgets_by_nodes_with(nil, allow_errors: false, first: 1)
        expect(widgets).to match([
          string_hash_of(widget3, :id)
        ])

        unfiltered_widget_currencies = list_widget_currencies_by_nodes(first: 1)
        expect(unfiltered_widget_currencies).to match([{
          "id" => "USD",
          case_correctly("widget_names") => {
            case_correctly("page_info") => {
              case_correctly("end_cursor") => /\w+/,
              case_correctly("start_cursor") => /\w+/,
              case_correctly("has_next_page") => false,
              case_correctly("has_previous_page") => false
            },
            case_correctly("total_edge_count") => 2,
            "nodes" => ["thing123", "thing234"]
          },
          case_correctly("widget_options") => {
            "colors" => [enum_value("BLUE"), enum_value("RED")],
            "sizes" => [enum_value("MEDIUM"), enum_value("SMALL")]
          },
          case_correctly("widget_tags") => ["abc", "def", "ghi", "jkl", "mno", "pqr"],
          case_correctly("widget_fee_currencies") => ["CAD", "USD"]
        }])

        full_text_query_search_results = list_widgets_with(:name, filter: {"name_text" => {matches_query: {query: "thing123"}}}, order_by: [:name_ASC])
        expect(full_text_query_search_results).to match([
          string_hash_of(widget1, :id, :name),
          string_hash_of(widget2, :id, :name)
        ])

        # Try passing an explicit `nil` for the `allowed_edits_per_term` parameter; it should get a GraphQL validation error instead of a runtime Exception.
        response = query_widgets_with(:name, allow_errors: true, filter: {"name_text" => {matches_query: {query: "thing123", allowed_edits_per_term: nil}}}, order_by: [:name_ASC])
        expect(response["errors"].size).to eq(1)
        expect(response.dig("errors", 0)).to include("message" => a_string_including("Argument '#{case_correctly "allowed_edits_per_term"}'", "has an invalid value (null)."))

        full_text_query_no_fuzziness_search_results = list_widgets_with(:name, filter: {"name_text" => {matches_query: {query: "thing123", allowed_edits_per_term: :NONE}}}, order_by: [:name_ASC])
        expect(full_text_query_no_fuzziness_search_results).to match([
          string_hash_of(widget1, :id, :name)
        ])

        phrase_search_results = list_widgets_with(:name, filter: {"name_text" => {matches_phrase: {phrase: "thin"}}}, order_by: [:name_ASC])
        expect(phrase_search_results).to match([
          string_hash_of(widget1, :id, :name),
          string_hash_of(widget2, :id, :name)
        ])

        # Test the matches_query_with_prefix filter functionality with prefix matching
        query_with_prefix_search_results = list_widgets_with(:description, filter: {"description" => {matches_query_with_prefix: {query_with_prefix: "re", allowed_edits_per_term: :NONE, require_all_terms: true}}}, order_by: [:name_ASC])
        expect(query_with_prefix_search_results).to match([
          string_hash_of(widget3, :id, :description),
          string_hash_of(widget2, :id, :description)
        ])

        fuzzy_query_with_prefix_results = list_widgets_with(:description, filter: {"description" => {matches_query_with_prefix: {query_with_prefix: "re widg", allowed_edits_per_term: :ONE, require_all_terms: true}}}, order_by: [:name_ASC])
        expect(fuzzy_query_with_prefix_results).to match([
          string_hash_of(widget3, :id, :description),
          string_hash_of(widget2, :id, :description)
        ])

        unordered_query_with_prefix_results = list_widgets_with(:description, filter: {"description" => {matches_query_with_prefix: {query_with_prefix: "widge blu sma", allowed_edits_per_term: :ONE, require_all_terms: true}}}, order_by: [:name_ASC])
        expect(unordered_query_with_prefix_results).to match([
          string_hash_of(widget1, :id, :description)
        ])

        # Test all_of with complex combinations
        widgets = list_widgets_with(:amount_cents,
          filter: {
            "all_of" => [
              {
                "any_of" => [
                  {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["abc"]}}},
                  {"amount_cents" => {"gt" => 150}}
                ]
              },
              {
                "any_of" => [
                  {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["unfound_tag"]}}},
                  {"amount_cents" => {"lt" => 150}}
                ]
              }
            ]
          })

        expect(widgets).to eq([
          string_hash_of(widget1, :id, :amount_cents)
        ])

        # Test all_of with not
        widgets = list_widgets_with(:amount_cents,
          filter: {
            "all_of" => [
              {"amount_cents" => {"gt" => 50}},
              {"not" => {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi"]}}}}
            ]
          },
          order_by: [:amount_cents_ASC])

        expect(widgets).to eq([
          string_hash_of(widget1, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Test not: {all_of: [...]}
        widgets = list_widgets_with(:amount_cents,
          filter: {
            "not" => {
              "all_of" => [
                {"amount_cents" => {"gt" => 150}},
                {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi"]}}}
              ]
            }
          },
          order_by: [:amount_cents_ASC])

        expect(widgets).to eq([
          string_hash_of(widget1, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Test all_of with empty filter
        widgets = list_widgets_with(:amount_cents,
          filter: {
            "all_of" => [
              {}, # matches all documents
              {"amount_cents" => {"gt" => 150}}
            ]
          },
          order_by: [:amount_cents_ASC])

        expect(widgets).to eq([
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Test all_of with empty predicates
        widgets = list_widgets_with(:amount_cents,
          filter: {
            "all_of" => [
              {"tags" => {}}, # matches all documents
              {"amount_cents" => {"gt" => 150}}
            ]
          },
          order_by: [:amount_cents_ASC])

        expect(widgets).to eq([
          string_hash_of(widget2, :id, :amount_cents),
          string_hash_of(widget3, :id, :amount_cents)
        ])

        # Test all_of with not and empty predicates
        widgets = list_widgets_with(:amount_cents,
          filter: {
            "all_of" => [
              {"not" => {}}, # matches no documents
              {"amount_cents" => {"gt" => 50}}
            ]
          },
          order_by: [:amount_cents_ASC])

        expect(widgets).to eq([])

        test_widget_search_highlighting(widget1, widget2, widget3)
      end

      it "correctly scopes results to the queried interface level across a multi-level type hierarchy", :expect_search_routing do
        established_on_asc = :"#{case_correctly("established_on")}_ASC"
        id_desc = :"#{case_correctly("id")}_DESC"
        dc_index = index_definition_name_for("distribution_channels")
        ps_index = index_definition_name_for("physical_stores")
        both_indices = "#{dc_index},#{ps_index}"

        # The DistributionChannel hierarchy has two branches:
        #   DistributionChannel (index: distribution_channels)
        #   ├── Wholesale            (interface, inherits distribution_channels)
        #   │   ├── DirectWholesaler (concrete, distribution_channels index)
        #   │   └── BrokerWholesaler (concrete, distribution_channels index)
        #   └── Retail               (interface, inherits distribution_channels)
        #       └── Store            (interface, inherits distribution_channels)
        #           ├── OnlineStore  (concrete, distribution_channels index)
        #           └── PhysicalStore (concrete, physical_stores index)
        #
        # The critical behavior under test: querying at a sub-interface level (e.g. retailers, stores)
        # must filter OUT non-subtypes in the shared index (e.g. Wholesale subtypes when querying stores).
        index_records(
          physical_store1 = build(:physical_store, established_on: "2019-03-10", active: true),
          physical_store2 = build(:physical_store, established_on: "2022-08-05", active: true),
          online_store1 = build(:online_store, established_on: "2020-01-15", active: true, name: "Example Marketplace"),
          online_store2 = build(:online_store, established_on: "2021-06-20", active: true),
          build(:direct_wholesaler, active: true),
          wholesaler2 = build(:broker_wholesaler, active: false)
        )

        store_fragments = [
          "...on PhysicalStore { id __typename established_on }",
          "...on OnlineStore { id __typename established_on }"
        ]
        wholesale_fragment = "...on DirectWholesaler { id __typename active }"
        all_channel_fragments = store_fragments + [wholesale_fragment, "...on BrokerWholesaler { id __typename active }"]

        expected_store_typenames = %w[PhysicalStore PhysicalStore OnlineStore OnlineStore]

        # Querying at the top-level DistributionChannel interface returns all concrete types,
        # including DirectWholesaler and BrokerWholesaler.
        channels = list_distribution_channels_with(*all_channel_fragments)
        expect(channels.map { |c| c["__typename"] }).to contain_exactly(
          *expected_store_typenames, "DirectWholesaler", "BrokerWholesaler"
        )
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Querying at the Retail interface excludes wholesalers, even though they live in
        # the same distribution_channels index.
        retailers = list_retailers_with(*store_fragments)
        expect(retailers.map { |r| r["__typename"] }).to contain_exactly(*expected_store_typenames)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Querying at the Store interface likewise excludes wholesalers.
        stores = list_stores_with(*store_fragments)
        expect(stores.map { |s| s["__typename"] }).to contain_exactly(*expected_store_typenames)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Using `nodes` (instead of `edges { node }`) also works. This exercises the `nodes`
        # code path where the field type is list-wrapped (e.g. `[Store!]!`).
        stores_via_nodes = list_stores_via_nodes_with(*store_fragments)
        expect(stores_via_nodes.map { |s| s["__typename"] }).to contain_exactly(*expected_store_typenames)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Filters apply within the correct scope at each level.
        # At distribution_channels: active=false matches only wholesaler2.
        inactive = list_distribution_channels_with(*all_channel_fragments, filter: {active: {equal_to_any_of: [false]}})
        expect(inactive.map { |c| c["__typename"] }).to contain_exactly("BrokerWholesaler")
        expect(inactive.map { |c| c["id"] }).to contain_exactly(wholesaler2.fetch(:id))
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # At retailers: established_on filter applies, and wholesalers are still excluded.
        retailers_after_2020 = list_retailers_with(*store_fragments, filter: {established_on: {gte: "2020-01-01"}})
        expect(retailers_after_2020.map { |r| r["id"] }).to contain_exactly(
          online_store1.fetch(:id), online_store2.fetch(:id),
          physical_store2.fetch(:id)
        )
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Sort by established_on at the stores level spans both indices correctly.
        stores_sorted = list_stores_with(*store_fragments, order_by: [established_on_asc])
        expect(stores_sorted.map { |s| s["id"] }).to eq([
          physical_store1.fetch(:id),
          online_store1.fetch(:id),
          online_store2.fetch(:id),
          physical_store2.fetch(:id)
        ])
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Pagination at the distribution_channels level covers all types.
        channels_page, page_info = list_distribution_channels_and_page_info_with(
          *all_channel_fragments,
          first: 4,
          order_by: [id_desc]
        )
        expect(channels_page.size).to eq(4)
        expect(page_info).to include(case_correctly("has_next_page") => true)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Filter by ID spans indices and respects the __typename scope at each query level.
        stores_by_id = list_stores_with(
          *store_fragments,
          filter: {id: {equal_to_any_of: [physical_store1.fetch(:id), online_store1.fetch(:id)]}}
        )
        expect(stores_by_id.map { |s| [s["id"], s["__typename"]] }).to contain_exactly(
          [physical_store1.fetch(:id), "PhysicalStore"],
          [online_store1.fetch(:id), "OnlineStore"]
        )
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # Aggregations respect the same __typename scoping as document queries.
        store_agg_count = call_graphql_query("query { #{case_correctly("store_aggregations")} { nodes { #{case_correctly("count")} } } }")
          .dig("data", case_correctly("store_aggregations"), "nodes", 0, case_correctly("count"))
        expect(store_agg_count).to eq(expected_store_typenames.size)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # `_typename` filter allows querying by concrete subtype across multiple indexes and
        # branches of the type hierarchy. `DirectWholesaler` is in the shared `distribution_channels`
        # index; `PhysicalStore` has a dedicated index using `constant_keyword` for `__typename`.
        typename_key = case_correctly("_typename").to_sym
        wholesaler_or_physical = list_distribution_channels_with(
          *all_channel_fragments,
          filter: {typename_key => {equal_to_any_of: ["DirectWholesaler", "PhysicalStore"]}}
        )
        expect(wholesaler_or_physical.map { |c| c["__typename"] }).to contain_exactly("DirectWholesaler", "PhysicalStore", "PhysicalStore")
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # A __typename filter targeting only PhysicalStore narrows to just the physical_stores index.
        physical_stores_only = list_distribution_channels_with(
          *all_channel_fragments,
          filter: {typename_key => {equal_to_any_of: ["PhysicalStore"]}}
        )
        expect(physical_stores_only.map { |c| c["__typename"] }).to contain_exactly("PhysicalStore", "PhysicalStore")
        expect(index_search_expressions_from_queries("main").last(1)).to eq [ps_index]

        # A __typename filter targeting both wholesaler types narrows to just the distribution_channels index.
        wholesalers_only = list_distribution_channels_with(
          *all_channel_fragments,
          filter: {typename_key => {equal_to_any_of: ["DirectWholesaler", "BrokerWholesaler"]}}
        )
        expect(wholesalers_only.map { |c| c["__typename"] }).to contain_exactly("DirectWholesaler", "BrokerWholesaler")
        expect(index_search_expressions_from_queries("main").last(1)).to eq [dc_index]

        # `_typename` filter interacts correctly with automatic `__typename` scoping at a sub-interface level.
        # Filtering `retailers` to `OnlineStore OR PhysicalStore` returns all retailers (the full set),
        # confirming both the shared-index and dedicated-index subtypes are matched correctly.
        all_retailers = list_retailers_with(
          *store_fragments,
          filter: {typename_key => {equal_to_any_of: ["OnlineStore", "PhysicalStore"]}}
        )
        expect(all_retailers.map { |r| r["__typename"] }).to contain_exactly(*expected_store_typenames)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # `_typename` filter also works on aggregations, including across indexes.
        wholesaler_or_physical_agg_count = call_graphql_query(<<~QUERY)
          query {
            #{case_correctly("distribution_channel_aggregations")}(filter: {
              #{typename_key}: { #{case_correctly("equal_to_any_of")}: ["DirectWholesaler", "PhysicalStore"] }
            }) {
              nodes { #{case_correctly("count")} }
            }
          }
        QUERY
          .dig("data", case_correctly("distribution_channel_aggregations"), "nodes", 0, case_correctly("count"))
        expect(wholesaler_or_physical_agg_count).to eq(wholesaler_or_physical.size)
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]

        # A `_typename` filter that matches no type leaves no index to search, so the query is not sent to the
        # datastore. A grouped aggregation must still return no nodes, as it does when no document matches.
        channels_of_no_type_grouped_by_name = call_graphql_query(<<~QUERY)
          query {
            #{case_correctly("distribution_channel_aggregations")}(filter: {
              #{typename_key}: { #{case_correctly("equal_to_any_of")}: [] }
            }) {
              nodes {
                #{case_correctly("grouped_by")} { name }
                #{case_correctly("count")}
              }
            }
          }
        QUERY
          .dig("data", case_correctly("distribution_channel_aggregations"), "nodes")
        expect(channels_of_no_type_grouped_by_name).to eq []

        # all_highlights resolves against the concrete type (OnlineStore), not the abstract root
        # (DistributionChannel). OnlineStore.name is absent from DistributionChannel — without
        # __typename-aware type resolution the highlight would be silently dropped.
        highlights_by_id = query_all_highlights("retailers", filter: {
          "name" => {"contains" => {"any_substring_of" => ["Marketplace"]}}
        })
        expect(highlights_by_id).to eq({
          online_store1.fetch(:id) => [
            {"path" => ["name"], "snippets" => ["<em>Example Marketplace</em>"]}
          ]
        })
        expect(index_search_expressions_from_queries("main").last(1)).to eq [both_indices]
      end

      it "supports querying a type that is both indexed (via interface inheritance) and embedded as a field on another type" do
        # Person is dual-role: it inherits the `named_inventors` index from NamedInventor, and
        # is also embedded as Manufacturer.ceo. Both roles must work correctly in the same run:
        # the indexer injects __typename when preparing Person for named_inventors, but omits it
        # when preparing Person for the manufacturers index (where ceo has no __typename mapping).
        person = build(:person, name: "Alice", nationality: "Canadian")
        company = build(:company, name: "Acme", stock_ticker: "ACME")

        index_records(
          person,
          company,
          build(:manufacturer, name: "m1", ceo: person.as_embedded)
        )

        # Querying named_inventors returns both concrete subtypes, distinguished by __typename.
        inventors = query_abstract_type_with(
          case_correctly("named_inventors"),
          "...on Person { id __typename name nationality }",
          "...on Company { id __typename name #{case_correctly("stock_ticker")} }"
        ).dig("data", case_correctly("named_inventors"), "edges").map { |e| e.fetch("node") }

        expect(inventors).to contain_exactly(
          {"id" => person.fetch(:id), "__typename" => "Person", "name" => "Alice", "nationality" => "Canadian"},
          {"id" => company.fetch(:id), "__typename" => "Company", "name" => "Acme", case_correctly("stock_ticker") => "ACME"}
        )

        # Person embedded as Manufacturer.ceo is also queryable, with no __typename in the result.
        manufacturers = call_graphql_query(<<~QUERY).dig("data", "manufacturers", "nodes")
          query {
            manufacturers {
              nodes {
                name
                ceo { name nationality }
              }
            }
          }
        QUERY

        expect(manufacturers).to contain_exactly(
          {"name" => "m1", "ceo" => {"name" => "Alice", "nationality" => "Canadian"}}
        )
      end

      it "supports fetching interface fields" do
        index_into(
          graphql,
          build(:widget, name: "w1", inventor: build(:person, name: "Bob", nationality: "Ukrainian").as_embedded),
          build(:widget, name: "w2", inventor: build(:company, name: "Clippy", stock_ticker: "CLIP").as_embedded),
          build(:component, name: "c1", created_at: "2021-01-01T12:30:00Z"),
          build(:electrical_part, name: "e1"),
          build(:mechanical_part, name: "m1"),
          build(:manufacturer, name: "m2", ceo: build(:person, name: "Alice", nationality: "Canadian").as_embedded)
        )

        results = call_graphql_query(<<~EOS).dig("data", case_correctly("named_entities"), "edges").map { |e| e["node"] }
          query {
            named_entities(order_by: [name_ASC]) {
              edges {
                node {
                  name

                  ... on Widget {
                    named_inventor {
                      name

                      ... on Person {
                        nationality
                      }

                      ... on Company {
                        stock_ticker
                      }
                    }
                  }

                  ... on Component {
                    created_at
                  }

                  ... on Manufacturer {
                    ceo {
                      name
                      nationality
                    }
                  }
                }
              }
            }
          }
        EOS

        expect(results).to eq [
          {"name" => "c1", case_correctly("created_at") => "2021-01-01T12:30:00.000Z"},
          {"name" => "e1"},
          {"name" => "m1"},
          {"name" => "m2", "ceo" => {"name" => "Alice", "nationality" => "Canadian"}},
          {"name" => "w1", case_correctly("named_inventor") => {"name" => "Bob", "nationality" => "Ukrainian"}},
          {"name" => "w2", case_correctly("named_inventor") => {"name" => "Clippy", case_correctly("stock_ticker") => "CLIP"}}
        ]
      end

      it "returns nodes when querying only `__typename` with no other fields" do
        index_records(
          build(:address),
          build(:address),
          build(:electrical_part),
          build(:mechanical_part)
        )

        # Concrete type: nodes { __typename }
        address_nodes = call_graphql_query(<<~QUERY).dig("data", "addresses", "nodes")
          query { addresses { nodes { __typename } } }
        QUERY
        expect(address_nodes).to contain_exactly(
          {"__typename" => "Address"},
          {"__typename" => "Address"}
        )

        # Concrete type: edges { node { __typename } }
        address_edges = call_graphql_query(<<~QUERY).dig("data", "addresses", "edges")
          query { addresses { edges { node { __typename } } } }
        QUERY
        expect(address_edges).to contain_exactly(
          {"node" => {"__typename" => "Address"}},
          {"node" => {"__typename" => "Address"}}
        )

        # Abstract type: nodes { __typename } (no type-specific fragments)
        part_nodes = call_graphql_query(<<~QUERY).dig("data", "parts", "nodes")
          query { parts { nodes { __typename } } }
        QUERY
        expect(part_nodes).to contain_exactly(
          {"__typename" => "ElectricalPart"},
          {"__typename" => "MechanicalPart"}
        )
      end

      it "returns disjoint fields selected across both `nodes` and `edges { node }`" do
        index_records(
          build(:widget, id: "w1", name: "Gadget", amount_cents: 150),
          build(:electrical_part, id: "e1", name: "Resistor", voltage: 12),
          build(:mechanical_part, id: "m1", name: "Gear")
        )

        widgets_response = call_graphql_query(<<~QUERY).dig("data", "widgets")
          query {
            widgets {
              nodes {
                name
              }
              edges {
                node {
                  amount_cents
                }
              }
            }
          }
        QUERY

        expect(widgets_response).to eq(
          "nodes" => [{"name" => "Gadget"}],
          "edges" => [{"node" => {case_correctly("amount_cents") => 150}}]
        )

        parts_response = call_graphql_query(<<~QUERY).dig("data", "parts")
          query {
            parts {
              nodes {
                ... on MechanicalPart {
                  name
                }
              }
              edges {
                node {
                  ... on ElectricalPart {
                    voltage
                  }
                }
              }
            }
          }
        QUERY

        expect(parts_response.fetch("nodes")).to contain_exactly({}, {"name" => "Gear"})
        expect(parts_response.fetch("edges")).to contain_exactly(
          {"node" => {}},
          {"node" => {"voltage" => 12}}
        )
      end

      it "preserves every element of a nested list of objects when `_source.includes` selects only a list subfield that is populated, empty, or absent" do
        index_into(
          graphql,
          build(
            :team,
            id: "t1",
            seasons: [
              build(:team_season, year: 2020, notes: ["a"]),
              build(:team_season, year: 2021, notes: []),
              build(:team_season, year: 2022, notes: nil)
            ]
          )
        )

        teams = call_graphql_query(<<~QUERY).dig("data", "teams", "nodes")
          query {
            teams {
              nodes {
                seasons_nested {
                  notes
                }
                seasons_object {
                  notes
                }
              }
            }
          }
        QUERY

        expect(teams).to eq([
          {
            case_correctly("seasons_nested") => [{"notes" => ["a"]}, {"notes" => []}, {"notes" => []}],
            case_correctly("seasons_object") => [{"notes" => ["a"]}, {"notes" => []}, {"notes" => []}]
          }
        ])

        expect(performed_search_bodies("main").last.dig("_source", "includes")).to contain_exactly(
          case_correctly("seasons_nested"),
          case_correctly("seasons_object")
        )
      end

      it "compiles double-negation `not: { equal_to_any_of: [null] }` filters to an `exists` filter" do
        index_records(
          widget_with_name = build(:widget, id: "w1", name: "alpha"),
          build(:widget, id: "w2", name: nil)
        )

        expected_query_dsl = {
          "bool" => {
            "filter" => [
              {
                "bool" => {
                  "filter" => [
                    {"exists" => {"field" => "name"}}
                  ]
                }
              }
            ]
          }
        }

        field_negated_widgets = list_widgets_with(:name, filter: {name: {not: {equal_to_any_of: [nil]}}})
        expect(field_negated_widgets).to eq([string_hash_of(widget_with_name, :id, :name)])
        expect(performed_search_bodies("main").last.fetch("query")).to eq(expected_query_dsl)

        top_negated_widgets = list_widgets_with(:name, filter: {not: {name: {equal_to_any_of: [nil]}}})
        expect(top_negated_widgets).to eq([string_hash_of(widget_with_name, :id, :name)])
        expect(performed_search_bodies("main").last.fetch("query")).to eq(expected_query_dsl)
      end

      describe "`list` filtering behavior" do
        it "supports filtering on scalar lists, nested object lists, and embedded object lists", :expect_index_exclusions do
          index_records(
            build(
              :team,
              id: "t1",
              current_name: "Aces",
              details: build(:team_details, count: 5),
              past_names: ["Pilots", "Pink Sox"],
              won_championships_at: [],
              forbes_valuations: [200_000_000, 5],
              seasons: [build(:team_season, record: build(:team_record, wins: 50, losses: 12))],
              current_players: [
                build(:player, name: "Babe Truth", nicknames: ["The Truth"], seasons: [
                  build(:player_season, awards: ["MVP", "Rookie of the Year", "Cy Young"], games_played: 160),
                  build(:player_season, awards: ["Gold Glove"], games_played: 120)
                ])
              ]
            ),
            build(
              :team,
              id: "t2",
              current_name: "Bees",
              details: build(:team_details, count: 15),
              past_names: ["Pink Sox", "Ace Piloteers"],
              won_championships_at: ["2013-11-27T02:30:00Z", "2013-11-27T22:30:00Z"],
              forbes_valuations: [],
              seasons: [
                build(:team_season, record: build(:team_record, wins: 100, losses: 12)),
                build(:team_season, record: build(:team_record, wins: 3, losses: 60))
              ],
              current_players: [
                build(:player, name: "Babe Truth", nicknames: ["The Babe", "Bambino"], seasons: [
                  build(:player_season, awards: ["Silver Slugger"], games_played: 100)
                ]),
                build(:player, name: "Johnny Rocket", nicknames: ["The Rocket"], seasons: [])
              ]
            ),
            build(
              :team,
              id: "t3",
              current_name: "Cyclones",
              details: build(:team_details, count: 4),
              past_names: ["Pilots"],
              won_championships_at: ["2003-10-27T19:30:00Z"],
              forbes_valuations: [0, 50_000_000, 100_000_000],
              seasons: [build(:team_season, record: build(:team_record, wins: 50, losses: 12))],
              current_players: [
                build(:player, name: "Ichiro", nicknames: ["Bambino"], seasons: [
                  build(:player_season, awards: ["MVP"], games_played: 50, year: nil),
                  build(:player_season, awards: ["RoY"], games_played: 90, year: nil)
                ]),
                build(:player, name: "Babe Truth", nicknames: ["The Wizard"], seasons: [
                  build(:player_season, awards: ["Gold Glove"], games_played: 150)
                ])
              ]
            ),
            build(
              :team,
              details: build(:team_details, count: 12),
              id: "t4",
              current_name: "Dukes",
              past_names: ["Pill Bugs"],
              won_championships_at: ["2005-10-27T12:30:00Z"],
              forbes_valuations: [42],
              seasons: [build(:team_season, record: build(:team_record, wins: 50, losses: 12))],
              current_players: []
            )
          )

          # Verify that if we filter on a rollover field with a range that excludes all indices, we get back no results rather than an
          # "indices are not configured" error.
          teams = query_teams_with(filter: {formed_on: {gt: "9999-01-01"}})
          expect(teams).to eq []

          # Verify `any_satisfy: {...}` with all null predicates on a list-of-scalars field.
          results = query_teams_with(filter: {past_names: {any_satisfy: {equal_to_any_of: nil}}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `any_satisfy: {...}` with all null predicates on a nested field.
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {name: {equal_to_any_of: nil}}}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `any_satisfy: {...}` on a list-of-scalars field.
          results = query_teams_with(filter: {past_names: {any_satisfy: {equal_to_any_of: ["Pilots", "Other"]}}})
          # t1 and t3 both have Pilots as a past name.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          # Verify `any_satisfy: {...}` with substring filtering
          results = query_teams_with(filter: {past_names: {any_satisfy: {contains: {any_substring_of: ["Pilot"]}}}})
          # t1, t2, and t3 all have Pilot in a past name.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}]
          # Verify `any_satisfy: {...}` with substring filtering
          results = query_teams_with(filter: {past_names: {any_satisfy: {starts_with: {any_prefix_of: ["Pill"]}}}})
          # t4 has a past name "Pill Bugs"
          expect(results).to eq [{"id" => "t4"}]

          # Verify `any_satisfy: {...}` on a list-of-numbers field with range operators.
          results = query_teams_with(filter: {forbes_valuations: {any_satisfy: {gt: 50_000}}})
          # t1 and t3 both have a valuation > 50,000.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {forbes_valuations: {any_satisfy: {gt: 1, lt: 100}}})
          # t1 and t3 both have a valuation in the exclusive range 1 to 100.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t4"}]

          # Verify `not: {any_satisfy: ...}` on a list-of-scalars field.
          results = query_teams_with(filter: {past_names: {not: {any_satisfy: {equal_to_any_of: ["Pilots", "Other"]}}}})
          # t2 matches because it does not have Pilots or Other in its list of names.
          # t4 matches because its list of names is empty, and therefore does not have Pilots or Other in its list of names.
          expect(results).to eq [{"id" => "t2"}, {"id" => "t4"}]

          # Verify `any_satisfy: {time_of_day: ...}` on a list-of-timestamps field.
          results = query_teams_with(filter: {won_championships_at: {any_satisfy: {time_of_day: {gt: "15:00:00"}}}})
          expect(results).to eq [{"id" => "t2"}, {"id" => "t3"}]

          # Verify `any_satisfy: {any_of: [...]}` on a list-of-scalars field.
          results = query_teams_with(filter: {forbes_valuations: {any_satisfy: {any_of: []}}})
          expect(results).to eq []
          results = query_teams_with(filter: {forbes_valuations: {any_satisfy: {any_of: [{gt: 50_000}]}}})
          # t1 and t3 both have a valuation > 50,000.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {forbes_valuations: {any_satisfy: {any_of: [{gt: 150_000_000}, {lt: 5}]}}})
          # t1 has 200_000_000; t3 has 0
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]

          # Verify `any_of: [...]` next to a sibling `any_satisfy: {any_of: [...]}`. Each filter produces its own
          # group of `should` clauses, and the two groups must both be true of a document.
          results = query_teams_with(filter: {
            any_of: [
              {current_name: {equal_to_any_of: ["Aces"]}},
              {current_name: {equal_to_any_of: ["Bees"]}}
            ],
            forbes_valuations: {any_satisfy: {any_of: [{gt: 150_000_000}, {lt: 5}]}}
          })
          # t1 and t2 match the `any_of`; t1 and t3 match the `any_satisfy`. Only t1 matches both.
          expect(results).to eq [{"id" => "t1"}]

          # Verify we can use the `any_satisfy` filter operator on a list-of-nested objects correctly.
          # Also, verify that the sub-objects are considered independently. Team t3 has a player with the name
          # "Babe Truth" and a player with the nickname "Bambino", but they aren't the same player so it should
          # not match.
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {
            name: {equal_to_any_of: ["Babe Truth"]},
            nicknames: {any_satisfy: {equal_to_any_of: ["Bambino"]}}
          }}})
          expect(results).to eq [{"id" => "t2"}]

          # Verify we can use `not` on a single field within an `any_satisfy`.
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {
            name: {equal_to_any_of: ["Babe Truth"]},
            nicknames: {not: {any_satisfy: {equal_to_any_of: ["Bambino"]}}}
          }}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]

          # Verify we can use `not` directly under `any_satisfy` on a nested field.
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {not: {
            name: {equal_to_any_of: ["Babe Truth"]},
            nicknames: {any_satisfy: {equal_to_any_of: ["Bambino"]}}
          }}}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}]

          # Verify `any_of: [emptyPredicate]` returns all results.
          results = query_teams_with(filter: {any_of: [{forbes_valuations: nil}]})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `any_of: [emptyPredicate, nonEmptyPredicate]` returns all results.
          results = query_teams_with(filter: {any_of: [{forbes_valuations: nil}, {id: {equal_to_any_of: ["t3"]}}]})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify we can use `any_of` directly under `any_satisfy` on a nested field.
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {any_of: [
            {name: {equal_to_any_of: ["Johnny Rocket"]}},
            {nicknames: {any_satisfy: {equal_to_any_of: ["The Truth"]}}}
          ]}}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}]

          # Verify `count` filtering on a root list-of-scalars field
          results = query_teams_with(filter: {past_names: {count: {gt: 1}}})
          # t1 and t2 have 2 past_names.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}]

          # Verify `count` nil filtering on a root list-of-scalars field
          results = query_teams_with(filter: {past_names: {count: {gt: nil}}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `count` filtering on a list-of-nested field
          results = query_teams_with(filter: {current_players_nested: {count: {gt: 1}}})
          # t2 and t3 have 2 players each.
          expect(results).to eq [{"id" => "t2"}, {"id" => "t3"}]

          # Verify `count` nil filtering on a list-of-nested field
          results = query_teams_with(filter: {current_players_nested: {count: {gt: nil}}})
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `count` filtering on a list-of-object field
          results = query_teams_with(filter: {current_players_object: {count: {gt: 1}}})
          # t2 and t3 have 2 players each.
          expect(results).to eq [{"id" => "t2"}, {"id" => "t3"}]

          # Verify `count` on a scalar field under a list-of-object field
          results = query_teams_with(filter: {current_players_object: {name: {count: {gt: 1}}}})
          # teams t2 and t3 have 2 players, each with a name.
          expect(results).to eq [{"id" => "t2"}, {"id" => "t3"}]

          # Verify `count` on a scalar field under a list-of-object field does not count `nil` values as part of the field's total count
          results = query_teams_with(filter: {current_players_object: {seasons_object: {year: {count: {lt: 2}}}}})
          # t1 has 1 player, with 2 seasons, each of which has `year` set, so it is not included.
          # t2 has 2 players--one with 1 season, one with zero seasons--so it is included.
          # t3 has 2 players with 3 total seasons; however on two of those, the year is `nil`, so the collection of player season years has only one element, so it's included.
          # t4 has no players, so the count is effectively 0, so it is included.
          expect(results).to eq [{"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify that a `count` schema field (distinct from the `count` operator on a list field) can still be filtered on
          results = query_teams_with(filter: {details: {count: {gt: 10}}})
          # t2 and t4 have details.count of 12 and 15
          expect(results).to eq [{"id" => "t2"}, {"id" => "t4"}]
          results = query_teams_with(filter: {seasons_object: {count: {any_satisfy: {gt: 0}}}})
          # All 4 teams have `count` values on their `seasons`.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]
          results = query_teams_with(filter: {seasons_object: {count: {count: {gt: 0}}}})
          # All 4 teams have `count` values on their `seasons`.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify the `count` of a subfield of an empty list is treated as 0
          results = query_teams_with(filter: {current_players_object: {nicknames: {count: {lt: 1}}}})
          # t4 has no players, so the count of `current_players_object.nicknames` is 0.
          expect(results).to eq [{"id" => "t4"}]

          # Verify `any_satisfy` and `count` on a list-of-object-of-objects field
          results = query_teams_with(filter: {current_players_object: {seasons_object: {awards: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}})
          # t1 and t3 both have players who have won an MVP
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_object: {seasons_object: {awards: {not: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}})
          # t2 and t4 both have no current players who have won an MVP award
          expect(results).to eq [{"id" => "t2"}, {"id" => "t4"}]
          results = query_teams_with(filter: {current_players_object: {seasons_object: {games_played: {any_satisfy: {any_of: [{gt: 150}, {lt: 100}]}}}}})
          # t1 and t3 have players with > 150 games played or < 100 games played
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_object: {seasons_object: {awards: {count: {gte: 3}}}}})
          # t1 has 4 awards and t3 has 3 awards
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]

          # Verify `any_satisfy` and `count` on a list-of-object-of-nested field
          results = query_teams_with(filter: {current_players_object: {seasons_nested: {any_satisfy: {awards: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}})
          # t1 and t3 both have players who have won an MVP
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_object: {seasons_nested: {any_satisfy: {awards: {not: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}}})
          # t1, t2 and t3 all have a player with a season in which they did not win MVP
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_object: {seasons_nested: {any_satisfy: {games_played: {any_of: [{gt: 150}, {lt: 100}]}}}}})
          # t1 and t3 have players with > 150 games played or < 100 games played
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_object: {seasons_nested: {any_satisfy: {awards: {count: {gt: 2}}}}}})
          # t1 has a player with a season with more than 2 awards
          expect(results).to eq [{"id" => "t1"}]

          # Verify `any_satisfy` and `count` on a list-of-nested-of-nested field
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_nested: {any_satisfy: {awards: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}}})
          # t1 and t3 both have players who have won an MVP
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_nested: {any_satisfy: {awards: {not: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}}}})
          # t1, t2 and t3 all have a player with a season in which they did not win MVP
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_nested: {any_satisfy: {games_played: {any_of: [{gt: 150}, {lt: 100}]}}}}}})
          # t1 and t3 have players with > 150 games played or < 100 games played
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_nested: {any_satisfy: {awards: {count: {gt: 2}}}}}}})
          # t1 has a player with a season with more than 2 awards
          expect(results).to eq [{"id" => "t1"}]

          # Verify `any_satisfy` and `count` on a list-of-nested-of-objects field
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_object: {awards: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}})
          # t1 and t3 both have players who have won an MVP
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_object: {awards: {not: {any_satisfy: {equal_to_any_of: ["MVP"]}}}}}}})
          # t2 and t3 both have a player who has never won the MVP award
          expect(results).to eq [{"id" => "t2"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_object: {games_played: {any_satisfy: {any_of: [{gt: 150}, {lt: 100}]}}}}}})
          # t1 and t3 have players with > 150 games played or < 100 games played
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}]
          results = query_teams_with(filter: {current_players_nested: {any_satisfy: {seasons_object: {awards: {count: {gt: 2}}}}}})
          # t1 has a player with a season with more than 2 awards
          expect(results).to eq [{"id" => "t1"}]

          # Verify `all_of: [...]` with 2 `any_satisfy` sub-clauses.
          results = query_teams_with(filter: {seasons_nested: {all_of: [
            # Note: we chose these fields (`record`, `wins`) because they use an alternate `name_in_index`,
            # and we want to verify that field name translation under `all_of` works correctly.
            {any_satisfy: {record: {wins: {gt: 95}}}},
            {any_satisfy: {record: {wins: {lt: 10}}}}
          ]}})
          # Only t2 has a season with more than 95 wins and a season with less than 10 wins
          expect(results).to eq [{"id" => "t2"}]

          # Verify `all_of: [{not: null}]` works as expected.
          results = query_teams_with(filter: {seasons_nested: {all_of: [{not: nil}]}})
          # No teams should be returned since the `nil` part of the filter expression evaluates to `true`.
          expect(results).to eq []

          # Verify `not: {all_of: [...]}` works as expected
          results = query_teams_with(filter: {seasons_nested: {not: {all_of: [
            {any_satisfy: {record: {wins: {gt: 95}}}},
            {any_satisfy: {record: {wins: {lt: 10}}}}
          ]}}})
          # Only t1, t3, and t4 should be returned as they do NOT have both a season with >95 wins AND a season with <10 wins
          expect(results).to eq [{"id" => "t1"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `all_of: [{not: null}]` works as expected.
          results = query_teams_with(filter: {seasons_nested: {all_of: [{all_of: nil}]}})
          # All teams should be returned since the `nil` part of the filter expression is treated as `true`.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          # Verify `all_of: [{}]` works as expected.
          results = query_teams_with(filter: {seasons_nested: {all_of: [{}]}})
          # All teams should be returned since the `nil` part of the filter expression is treated as `true`.
          expect(results).to eq [{"id" => "t1"}, {"id" => "t2"}, {"id" => "t3"}, {"id" => "t4"}]

          test_team_search_highlighting
        end

        it "statically (through the schema) disallows some filter features that do not work well with `any_satisfy`" do
          # `any_satisfy: {not: ...}` disallowed because we cannot implement it to work as a client would expect.
          expect_error_from(
            {past_names: {any_satisfy: {not: {equal_to_any_of: ["Pilots", "Other"]}}}},
            "InputObject '#{apply_derived_type_customizations("StringListElementFilterInput")}' doesn't accept argument 'not'"
          )

          # `any_satisfy: {equal_to_any_of: [null]}` disallowed because we cannot implement it to work as a client would expect
          # That looks like it would match a list field with a `null` element, but the `exists` operator we use for `equal_to_any_of: [null]`
          # doesn't support that:
          # https://www.elastic.co/guide/en/elasticsearch/reference/8.9/query-dsl-exists-query.html
          expect_error_from(
            {past_names: {any_satisfy: {equal_to_any_of: [nil]}}},
            "Argument '#{case_correctly "equal_to_any_of"}' on InputObject '#{apply_derived_type_customizations("StringListElementFilterInput")}' has an invalid value ([null])"
          )

          # `any_satisfy: {[multiple predicates that translate to distinct clauses]}` disallowed because the datastore does not require them to all be true of the same value to match a document
          expect_error_from(
            {forbes_valuations: {any_satisfy: {gt: 100, equal_to_any_of: [5]}}},
            "`#{case_correctly "any_satisfy"}: {#{case_correctly "equal_to_any_of"}: [5], gt: 100}` is not supported because it produces multiple filtering clauses under `#{case_correctly "any_satisfy"}`"
          )
        end

        def query_teams_with(expect_errors: false, **query_args)
          results = call_graphql_query(<<~QUERY, allow_errors: expect_errors)
            query {
              teams#{graphql_args(query_args)} {
                nodes {
                  id
                }
              }
            }
          QUERY

          expect_errors ? results.to_h : results.dig("data", "teams", "nodes")
        end

        def expect_error_from(filter, *error_snippets)
          expect {
            results = query_teams_with(filter: filter, expect_errors: true)
            expect(results.dig("errors", 0, "message")).to include(*error_snippets)
          }.to log_warning(a_string_including(*error_snippets))
        end
      end

      it "avoids sending the datastore duplicate queries" do
        results = call_graphql_query(<<~QUERY)
          query {
            total_count1: widgets {
              total_edge_count
            }

            total_count2: widgets {
              total_edge_count
            }
          }
        QUERY

        expect(results.dig("data", case_correctly("total_count1"), case_correctly("total_edge_count"))).to eq 0
        expect(results.dig("data", case_correctly("total_count2"), case_correctly("total_edge_count"))).to eq 0

        executed_queries_logs = logged_jsons_of_type("ElasticGraphQueryExecutorQueryDuration")
        expect(executed_queries_logs.size).to eq(1)
        expect(executed_queries_logs.first).to include({
          "datastore_request_count" => 1,
          "datastore_query_count" => 1
        })

        expect(performed_search_metadata("main").size).to eq 1
      end

      context "when multiple sources flow into the same index" do
        it "automatically excludes documents that have not received data from their primary `__self` source" do
          index_records(
            build(:widget, id: "w1", name: "Pre-Thingy", component_ids: ["c23", "c47"]),
            build(:component, id: "c23", name: "C")
          )

          nodes = call_graphql_query(<<~QUERY).dig("data", "components", "nodes")
            query {
              components { nodes { id } }
            }
          QUERY

          expect(nodes).to eq [{"id" => "c23"}]
        end
      end

      context "with nested fields" do
        let(:widget1) { build(:widget, options: build(:widget_options, color: "RED"), inventor: build(:person).as_embedded) }
        let(:widget2) { build(:widget, options: build(:widget_options, color: "BLUE"), inventor: build(:company).as_embedded) }

        before do
          index_records(widget1, widget2)
        end

        it "loads nested fields, with filtering support" do
          expected_widget1 = string_hash_of(widget1, :id, :name, :amount_cents,
            options: string_hash_of(widget1[:options], :size),
            inventor: string_hash_of(widget1[:inventor], :name, :nationality))

          expected_widget2 = string_hash_of(widget2, :id, :name, :amount_cents,
            options: string_hash_of(widget2[:options], :size),
            inventor: string_hash_of(widget2[:inventor], :name, :stock_ticker))

          expect(list_widgets_with_options_and_inventor).to contain_exactly(expected_widget1, expected_widget2)

          expect(list_widgets_with_options_and_inventor(
            filter: {options: {color: {equal_to_any_of: [enum_value(:RED)]}}}
          )).to contain_exactly(expected_widget1)

          expect(list_widgets_with_options_and_inventor(
            filter: {not: {options: {color: {equal_to_any_of: [enum_value(:RED)]}}}}
          )).to contain_exactly(expected_widget2)

          # equal_to_any_of set to 'nil' should not cause any filtering on that value.
          expect(list_widgets_with_options_and_inventor(
            filter: {options: {color: {equal_to_any_of: nil}}}
          )).to contain_exactly(expected_widget1, expected_widget2)

          # `{not: emptyPredicate}` should result in an always false filter
          expect(list_widgets_with_options_and_inventor(
            filter: {options: {color: {not: {equal_to_any_of: nil}}}}
          )).to eq []

          # `{not: nil}` should result in an always false filter
          expect(list_widgets_with_options_and_inventor(
            filter: {options: {color: {not: nil}}}
          )).to eq []

          # On type unions you can filter on a subfield that is present on all subtypes...
          expect(list_widgets_with_options_and_inventor(
            filter: {inventor: {name: {equal_to_any_of: [widget1.fetch(:inventor).fetch(:name)]}}}
          )).to contain_exactly(expected_widget1)

          expect(list_widgets_with_options_and_inventor(
            filter: {inventor: {name: {not: {equal_to_any_of: [widget1.fetch(:inventor).fetch(:name)]}}}}
          )).to contain_exactly(expected_widget2)

          stock_ticker_key = case_correctly("stock_ticker").to_sym
          # ...or on a subfield that is present on only some subtypes...
          expect(list_widgets_with_options_and_inventor(
            filter: {inventor: {stock_ticker_key => {equal_to_any_of: [widget2.fetch(:inventor).fetch(stock_ticker_key)]}}}
          )).to contain_exactly(expected_widget2)

          expect(list_widgets_with_options_and_inventor(
            filter: {inventor: {stock_ticker_key => {not: {equal_to_any_of: [widget2.fetch(:inventor).fetch(stock_ticker_key)]}}}}
          )).to contain_exactly(expected_widget1)

          typename_key = case_correctly("_typename").to_sym
          # ...or on the subfield's _typename (single underscore, since `__` prefix is reserved by the GraphQL spec)
          expect(list_widgets_with_options_and_inventor(
            filter: {inventor: {typename_key => {equal_to_any_of: ["Company"]}}}
          )).to contain_exactly(expected_widget2)

          expect(list_widgets_with_options_and_inventor(
            filter: {inventor: {typename_key => {equal_to_any_of: ["Person"]}}}
          )).to contain_exactly(expected_widget1)

          # On interfaces you can filter on a subfield that is present on all subtypes...
          expect(list_widgets_with_options_and_inventor(
            filter: {named_inventor: {name: {equal_to_any_of: [widget1.fetch(:inventor).fetch(:name)]}}}
          )).to contain_exactly(expected_widget1)

          expect(list_widgets_with_options_and_inventor(
            filter: {named_inventor: {name: {not: {equal_to_any_of: [widget1.fetch(:inventor).fetch(:name)]}}}}
          )).to contain_exactly(expected_widget2)

          stock_ticker_key = case_correctly("stock_ticker").to_sym
          # ...or on a subfield that is present on only some subtypes...
          expect(list_widgets_with_options_and_inventor(
            filter: {named_inventor: {stock_ticker_key => {equal_to_any_of: [widget2.fetch(:inventor).fetch(stock_ticker_key)]}}}
          )).to contain_exactly(expected_widget2)

          expect(list_widgets_with_options_and_inventor(
            filter: {named_inventor: {stock_ticker_key => {not: {equal_to_any_of: [widget2.fetch(:inventor).fetch(stock_ticker_key)]}}}}
          )).to contain_exactly(expected_widget1)

          # ...or on the subfield's _typename (single underscore, since `__` prefix is reserved by the GraphQL spec)
          expect(list_widgets_with_options_and_inventor(
            filter: {named_inventor: {typename_key => {equal_to_any_of: ["Company"]}}}
          )).to contain_exactly(expected_widget2)

          expect(list_widgets_with_options_and_inventor(
            filter: {named_inventor: {typename_key => {equal_to_any_of: ["Person"]}}}
          )).to contain_exactly(expected_widget1)
        end
      end

      def test_widget_search_highlighting(widget1, widget2, widget3)
        # Demonstrate we get empty lists of highlights when there are no filters.
        highlights_by_id = query_all_highlights("widgets")
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => [],
          widget2.fetch(:id) => [],
          widget3.fetch(:id) => []
        })
        highlights_by_id = query_highlights("widgets", "name, tags")
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => {"name" => [], "tags" => []},
          widget2.fetch(:id) => {"name" => [], "tags" => []},
          widget3.fetch(:id) => {"name" => [], "tags" => []}
        })

        # Demonstrate that we get search highlights based on the filters.
        highlights_by_id = query_all_highlights("widgets", filter: {
          "any_of" => [
            {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi", "jkl"]}}},
            {"name" => {"contains" => {"any_substring_of" => ["ing"]}}}
          ]
        })
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => [
            {"path" => ["name"], "snippets" => ["<em>thing123</em>"]}
          ],
          widget2.fetch(:id) => [
            {"path" => ["name"], "snippets" => ["<em>thing234</em>"]},
            {"path" => ["tags"], "snippets" => ["<em>ghi</em>", "<em>jkl</em>"]}
          ]
        })
        highlights_by_id = query_highlights("widgets", "name, tags", filter: {
          "any_of" => [
            {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi", "jkl"]}}},
            {"name" => {"contains" => {"any_substring_of" => ["ing"]}}}
          ]
        })
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => {
            "name" => ["<em>thing123</em>"],
            "tags" => []
          },
          widget2.fetch(:id) => {
            "name" => ["<em>thing234</em>"],
            "tags" => ["<em>ghi</em>", "<em>jkl</em>"]
          }
        })

        # Demonstrate that nested search highlight paths work, including with alternate `name_in_index`
        highlights_by_id = query_all_highlights("widgets", filter: {
          "the_options" => {
            "any_of" => [
              {"the_size" => {"equal_to_any_of" => [enum_value(:SMALL), enum_value(:MEDIUM)]}},
              {"color" => {"equal_to_any_of" => [enum_value(:RED)]}}
            ]
          }
        })
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => [
            {
              "path" => [case_correctly("the_options"), case_correctly("the_size")],
              "snippets" => ["<em>#{enum_value(:SMALL)}</em>"]
            }
          ],
          widget2.fetch(:id) => [
            {
              "path" => [case_correctly("the_options"), case_correctly("color")],
              "snippets" => ["<em>#{enum_value(:RED)}</em>"]
            },
            {
              "path" => [case_correctly("the_options"), case_correctly("the_size")],
              "snippets" => ["<em>#{enum_value(:SMALL)}</em>"]
            }
          ],
          widget3.fetch(:id) => [
            {
              "path" => [case_correctly("the_options"), case_correctly("color")],
              "snippets" => ["<em>#{enum_value(:RED)}</em>"]
            },
            {
              "path" => [case_correctly("the_options"), case_correctly("the_size")],
              "snippets" => ["<em>#{enum_value(:MEDIUM)}</em>"]
            }
          ]
        })
        highlights_by_id = query_highlights("widgets", "the_options { the_size, color }", filter: {
          "the_options" => {
            "any_of" => [
              {"the_size" => {"equal_to_any_of" => [enum_value(:SMALL), enum_value(:MEDIUM)]}},
              {"color" => {"equal_to_any_of" => [enum_value(:RED)]}}
            ]
          }
        })
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => {
            case_correctly("the_options") => {
              case_correctly("color") => [],
              case_correctly("the_size") => ["<em>#{enum_value(:SMALL)}</em>"]
            }
          },
          widget2.fetch(:id) => {
            case_correctly("the_options") => {
              case_correctly("color") => ["<em>#{enum_value(:RED)}</em>"],
              case_correctly("the_size") => ["<em>#{enum_value(:SMALL)}</em>"]
            }
          },
          widget3.fetch(:id) => {
            case_correctly("the_options") => {
              case_correctly("color") => ["<em>#{enum_value(:RED)}</em>"],
              case_correctly("the_size") => ["<em>#{enum_value(:MEDIUM)}</em>"]
            }
          }
        })

        # Demonstrate highlighting on a `graphql_only` field with a `name_in_index` of a child field
        highlights_by_id = query_highlights("widgets", "size", filter: {
          "size" => {"equal_to_any_of" => [enum_value(:SMALL), enum_value(:MEDIUM)]}
        })
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => {
            case_correctly("size") => ["<em>#{enum_value(:SMALL)}</em>"]
          },
          widget2.fetch(:id) => {
            case_correctly("size") => ["<em>#{enum_value(:SMALL)}</em>"]
          },
          widget3.fetch(:id) => {
            case_correctly("size") => ["<em>#{enum_value(:MEDIUM)}</em>"]
          }
        })

        # Demonstrate we can get *just* the highlights and no other fields off of the `edges`.
        # (Initially this did not work.)
        highlights = query_just_all_highlights("widgets", filter: {
          "tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi", "jkl"]}}
        })
        expect(highlights).to eq([
          [{"path" => ["tags"], "snippets" => ["<em>ghi</em>", "<em>jkl</em>"]}]
        ])
        highlights = query_just_highlights("widgets", "tags", filter: {
          "tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi", "jkl"]}}
        })
        expect(highlights).to eq([
          {"tags" => ["<em>ghi</em>", "<em>jkl</em>"]}
        ])

        # Demonstrate that we can request both `highlights` and `all_highlights` on the same query.
        highlights_by_id = query_highlights_and_all_highlights("widgets", "name, tags", filter: {
          "any_of" => [
            {"tags" => {"any_satisfy" => {"equal_to_any_of" => ["ghi", "jkl"]}}},
            {"name" => {"contains" => {"any_substring_of" => ["ing"]}}}
          ]
        })
        expect(highlights_by_id).to eq({
          widget1.fetch(:id) => {
            "highlights" => {
              "name" => ["<em>thing123</em>"],
              "tags" => []
            },
            case_correctly("all_highlights") => [
              {"path" => ["name"], "snippets" => ["<em>thing123</em>"]}
            ]
          },
          widget2.fetch(:id) => {
            "highlights" => {
              "name" => ["<em>thing234</em>"],
              "tags" => ["<em>ghi</em>", "<em>jkl</em>"]
            },
            case_correctly("all_highlights") => [
              {"path" => ["name"], "snippets" => ["<em>thing234</em>"]},
              {"path" => ["tags"], "snippets" => ["<em>ghi</em>", "<em>jkl</em>"]}
            ]
          }
        })
      end

      def test_team_search_highlighting
        # Test highlighting when searching on a list-of-strings field
        highlights_by_id = query_all_highlights("teams", filter: {
          "past_names" => {"any_satisfy" => {"contains" => {"any_substring_of" => ["Pil"]}}}
        })
        expect(highlights_by_id).to eq({
          "t1" => [{"path" => [case_correctly("past_names")], "snippets" => ["<em>Pilots</em>"]}],
          "t2" => [{"path" => [case_correctly("past_names")], "snippets" => ["<em>Ace Piloteers</em>"]}],
          "t3" => [{"path" => [case_correctly("past_names")], "snippets" => ["<em>Pilots</em>"]}],
          "t4" => [{"path" => [case_correctly("past_names")], "snippets" => ["<em>Pill Bugs</em>"]}]
        })
        highlights_by_id = query_highlights("teams", "past_names", filter: {
          "past_names" => {"any_satisfy" => {"contains" => {"any_substring_of" => ["Pil"]}}}
        })
        expect(highlights_by_id).to eq({
          "t1" => {case_correctly("past_names") => ["<em>Pilots</em>"]},
          "t2" => {case_correctly("past_names") => ["<em>Ace Piloteers</em>"]},
          "t3" => {case_correctly("past_names") => ["<em>Pilots</em>"]},
          "t4" => {case_correctly("past_names") => ["<em>Pill Bugs</em>"]}
        })

        # Test highlighting when searching on a string under a list-of-objects field
        highlights_by_id = query_all_highlights("teams", filter: {
          "current_players_object" => {"name" => {"any_satisfy" => {"contains" => {"any_substring_of" => ["Ichiro"]}}}}
        })
        expect(highlights_by_id).to eq({
          "t3" => [{"path" => [case_correctly("current_players_object"), "name"], "snippets" => ["<em>Ichiro</em>"]}]
        })
        highlights_by_id = query_highlights("teams", "current_players_object { name }", filter: {
          "current_players_object" => {"name" => {"any_satisfy" => {"contains" => {"any_substring_of" => ["Ichiro"]}}}}
        })
        expect(highlights_by_id).to eq({
          "t3" => {case_correctly("current_players_object") => {"name" => ["<em>Ichiro</em>"]}}
        })

        # Test highlighting when searching on a string under a list-of-nested-objects field
        highlights_by_id = query_all_highlights("teams", filter: {
          "current_players_nested" => {"any_satisfy" => {"name" => {"contains" => {"any_substring_of" => ["Ichiro"]}}}}
        })
        expect(highlights_by_id).to eq({
          "t3" => [{"path" => [case_correctly("current_players_nested"), "name"], "snippets" => ["<em>Ichiro</em>"]}]
        })
        highlights_by_id = query_highlights("teams", "current_players_nested { name }", filter: {
          "current_players_nested" => {"any_satisfy" => {"name" => {"contains" => {"any_substring_of" => ["Ichiro"]}}}}
        })
        expect(highlights_by_id).to eq({
          "t3" => {case_correctly("current_players_nested") => {"name" => ["<em>Ichiro</em>"]}}
        })
      end

      def list_widgets_with(fieldname, **query_args)
        query_widgets_with(fieldname, **query_args).dig("data", "widgets", "edges").map { |we| we.fetch("node") }
      end

      def list_widgets_and_page_info_with(fieldname, **query_args)
        response = query_widgets_with(fieldname, **query_args).dig("data", "widgets")

        page_info = response.fetch(case_correctly("page_info"))
        nodes = response.fetch("edges").map { |we| we.fetch("node") }

        [nodes, page_info]
      end

      def list_widgets_via_widgets_or_addresses(**query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly("widgets_or_addresses"), "edges").map { |we| we.fetch("node") }
          query {
            widgets_or_addresses#{graphql_args(query_args)} {
              edges {
                node {
                  ...on Widget {
                    id
                  }
                }
              }
            }
          }
        QUERY
      end

      def list_distribution_channels_with(*fragments, **query_args)
        field = case_correctly("distribution_channels")
        query_abstract_type_with(field, *fragments, **query_args).dig("data", field, "edges").map { |e| e.fetch("node") }
      end

      def list_distribution_channels_and_page_info_with(*fragments, **query_args)
        field = case_correctly("distribution_channels")
        response = query_abstract_type_with(field, *fragments, **query_args).dig("data", field)
        [response.fetch("edges").map { |e| e.fetch("node") }, response.fetch(case_correctly("page_info"))]
      end

      def list_retailers_with(*fragments, **query_args)
        query_abstract_type_with("retailers", *fragments, **query_args).dig("data", "retailers", "edges").map { |e| e.fetch("node") }
      end

      def list_stores_with(*fragments, **query_args)
        query_abstract_type_with("stores", *fragments, **query_args).dig("data", "stores", "edges").map { |e| e.fetch("node") }
      end

      def list_stores_via_nodes_with(*fragments, **query_args)
        query_abstract_type_via_nodes_with("stores", *fragments, **query_args).dig("data", "stores", "nodes")
      end

      def query_abstract_type_with(field, *fragments, allow_errors: false, **query_args)
        fragment_string = fragments.join("\n")
        call_graphql_query(<<~QUERY, allow_errors: allow_errors)
          query {
            #{field}#{graphql_args(query_args)} {
              #{case_correctly("page_info")} {
                #{case_correctly("end_cursor")}
                #{case_correctly("has_next_page")}
                #{case_correctly("has_previous_page")}
              }
              edges {
                node {
                  #{fragment_string}
                }
              }
            }
          }
        QUERY
      end

      def query_abstract_type_via_nodes_with(field, *fragments, **query_args)
        fragment_string = fragments.join("\n")
        call_graphql_query(<<~QUERY)
          query {
            #{field}#{graphql_args(query_args)} {
              nodes {
                #{fragment_string}
              }
            }
          }
        QUERY
      end

      def list_widgets_by_nodes_with(fieldname, **query_args)
        query_widgets_by_nodes_with(fieldname, **query_args).dig("data", "widgets", "nodes")
      end

      def query_widgets_by_nodes_with(fieldname, allow_errors: false, **query_args)
        call_graphql_query(<<~QUERY, allow_errors: allow_errors)
          query {
            widgets#{graphql_args(query_args)} {
              nodes {
                id
                #{fieldname}
              }
            }
          }
        QUERY
      end

      def query_widgets_with(fieldname, allow_errors: false, **query_args)
        call_graphql_query(<<~QUERY, allow_errors: allow_errors)
          query {
            widgets#{graphql_args(query_args)} {
              page_info {
                end_cursor
                has_next_page
              }
              edges {
                node {
                  id
                  #{fieldname}
                }
              }
            }
          }
        QUERY
      end

      def query_highlights(root_field, highlights_subfields, **query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly(root_field), "edges").to_h { |e| [e.dig("node", "id"), e.dig(case_correctly("highlights"))] }
          query {
            #{root_field}#{graphql_args(query_args)} {
              edges {
                node {
                  id
                }

                highlights {
                  #{highlights_subfields}
                }
              }
            }
          }
        QUERY
      end

      def query_all_highlights(root_field, **query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly(root_field), "edges").to_h { |e| [e.dig("node", "id"), e.dig(case_correctly("all_highlights"))] }
          query {
            #{root_field}#{graphql_args(query_args)} {
              edges {
                node {
                  id
                }

                all_highlights {
                  path
                  snippets
                }
              }
            }
          }
        QUERY
      end

      def query_highlights_and_all_highlights(root_field, highlights_subfields, **query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly(root_field), "edges").to_h { |e| [e.dig("node", "id"), e.except("node")] }
          query {
            #{root_field}#{graphql_args(query_args)} {
              edges {
                node {
                  id
                }

                highlights {
                  #{highlights_subfields}
                }

                all_highlights {
                  path
                  snippets
                }
              }
            }
          }
        QUERY
      end

      def query_just_highlights(root_field, highlights_subfields, **query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly(root_field), "edges").map { |e| e.dig(case_correctly("highlights")) }
          query {
            #{root_field}#{graphql_args(query_args)} {
              edges {
                highlights {
                  #{highlights_subfields}
                }
              }
            }
          }
        QUERY
      end

      def query_just_all_highlights(root_field, **query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly(root_field), "edges").map { |e| e.dig(case_correctly("all_highlights")) }
          query {
            #{root_field}#{graphql_args(query_args)} {
              edges {
                all_highlights {
                  path
                  snippets
                }
              }
            }
          }
        QUERY
      end

      def list_widget_currencies(widget_names_args: {}, expect_errors: false, **query_args)
        response = call_graphql_query(<<~QUERY, allow_errors: expect_errors)
          query {
            widget_currencies#{graphql_args(query_args)} {
              edges {
                node {
                  id
                  widget_names#{graphql_args(widget_names_args)} {
                    page_info {
                      start_cursor
                      end_cursor
                      has_next_page
                      has_previous_page
                    }

                    total_edge_count

                    edges {
                      node
                      cursor
                    }
                  }
                  widget_tags
                  widget_fee_currencies
                  widget_options {
                    sizes
                    colors
                  }
                }
              }
            }
          }
        QUERY

        return response if expect_errors
        response.dig("data", case_correctly("widget_currencies"), "edges").map { |we| we.fetch("node") }
      end

      def list_widget_currencies_by_nodes(**query_args)
        call_graphql_query(<<~QUERY).dig("data", case_correctly("widget_currencies"), "nodes")
          query {
            widget_currencies#{graphql_args(query_args)} {
              nodes {
                id
                widget_names {
                  page_info {
                    start_cursor
                    end_cursor
                    has_next_page
                    has_previous_page
                  }

                  total_edge_count

                  nodes
                }
                widget_tags
                widget_fee_currencies
                widget_options {
                  sizes
                  colors
                }
              }
            }
          }
        QUERY
      end

      def list_widgets_with_options_and_inventor(**widget_query_args)
        call_graphql_query(<<~QUERY).dig("data", "widgets", "edges").map { |we| we.fetch("node") }
          query {
            widgets#{graphql_args(widget_query_args)} {
              edges {
                node {
                  id
                  name
                  amount_cents

                  inventor {
                    ... on Person {
                      name
                      nationality
                    }

                    ... on Company {
                      name
                      stock_ticker
                    }
                  }

                  options {
                    size
                  }
                }
              }
            }
          }
        QUERY
      end
    end
  end
end
