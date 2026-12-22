# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

module ExampleProtobufValidators
  class PhoneNumber
    def self.valid?(value)
      /\A\+?[\d ]+\z/.match?(value)
    end
  end
end
