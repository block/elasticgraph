# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

require "date"
require "elastic_graph/constants"
require "elastic_graph/support/valid_time_zones"
require "json"

module ElasticGraph
  module ProtoIngestion
    # Validators for built-in scalars whose valid values are narrower than their protobuf type allows.
    # A scalar type registers one with `validate_protobuf_with`.
    module ScalarValidators
      # @private
      class JsonSafeLong
        def self.valid?(value)
          (JSON_SAFE_LONG_MIN..JSON_SAFE_LONG_MAX).cover?(value)
        end
      end

      # @private
      class Float
        def self.valid?(value)
          value.finite?
        end
      end

      # @private
      class Date
        REGEX = /\A\d{4}-\d{2}-\d{2}\z/

        def self.valid?(value)
          REGEX.match?(value) &&
            ::Date.valid_date?(value[0, 4].to_i, value[5, 2].to_i, value[8, 2].to_i)
        end
      end

      # Validates a `DateTime` encoded as a `google.protobuf.Timestamp`.
      # @private
      class Timestamp
        # The range that `google.protobuf.Timestamp` documents as valid:
        # https://protobuf.dev/reference/protobuf/google.protobuf/#timestamp
        SECONDS_RANGE = (::Time.utc(1).to_i..::Time.utc(9999, 12, 31, 23, 59, 59).to_i)
        NANOS_RANGE = (0..999_999_999)

        def self.valid?(value)
          SECONDS_RANGE.cover?(value.seconds) && NANOS_RANGE.cover?(value.nanos)
        end
      end

      # Validates a `DateTime` encoded as an ISO 8601 string.
      # @private
      class DateTimeString
        REGEX = /\A(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:[Zz]|[+-](\d{2}):(\d{2}))\z/

        def self.valid?(value)
          match = REGEX.match(value)
          return false unless match

          ::Date.valid_date?(match[1].to_i, match[2].to_i, match[3].to_i) &&
            (0..23).cover?(match[4].to_i) &&
            (0..59).cover?(match[5].to_i) &&
            (0..60).cover?(match[6].to_i) &&
            (!match[7] || ((0..23).cover?(match[7].to_i) && (0..59).cover?(match[8].to_i)))
        end
      end

      # @private
      class LocalTime
        def self.valid?(value)
          VALID_LOCAL_TIME_REGEX.match?(value)
        end
      end

      # @private
      class TimeZone
        def self.valid?(value)
          Support::VALID_TIME_ZONES.include?(value)
        end
      end

      # @private
      class Untyped
        def self.valid?(value)
          ::JSON.parse(value)
          true
        rescue ::JSON::ParserError
          false
        end
      end
    end
  end
end
