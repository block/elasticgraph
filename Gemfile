# Copyright 2024 - 2026 Block, Inc.
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.
#
# frozen_string_literal: true

source "https://rubygems.org", cooldown: 7

# Gems needed by the test suite and other CI checks.
group :development do
  gem "aws_lambda_ric", "~> 3.2", ">= 3.2.1"
  # graphql-c_parser is no longer a hard dependency, but we include it here for faster CI tests
  gem "graphql-c_parser", "~> 1.2", platforms: :ruby
  # Vendors precompiled `protoc` binaries, so neither CI nor contributors need a system `protoc` install.
  gem "grpc-tools", "~> 1.85", ">= 1.85.4"
  gem "benchmark-ips", "~> 2.15", ">= 2.15.1"
  gem "coderay", "~> 1.1", ">= 1.1.3"
  gem "factory_bot", "~> 6.6"
  gem "faker", "~> 3.8"
  # Pin to a GitHub SHA until Ruby 4.1 support has been released: https://github.com/briandunn/flatware/pull/129
  gem "flatware-rspec", "~> 2.4", platforms: :ruby, github: "briandunn/flatware", ref: "5fbccda334ca44ee34f1f9800b037067ad0afc4d"
  gem "httpx", "~> 1.9", ">= 1.9.1"
  gem "memory_profiler", "~> 1.1"
  gem "nokogiri", "~> 1.19", ">= 1.19.7"
  gem "method_source", "~> 1.1"
  gem "rack-test", "~> 2.3"
  gem "rspec", "~> 3.13", ">= 3.13.2"
  gem "rspec-retry", "~> 0.6", ">= 0.6.2"
  # We are waiting to upgrade to >= 2.27 until standardrb compatibility with rubocop plugins is fixed:
  # https://github.com/standardrb/standard/issues/701
  gem "rubocop-factory_bot", "~> 2.28.0"
  # We are waiting to upgrade to >= 0.7 until standardrb compatibility with rubocop plugins is fixed:
  # https://github.com/standardrb/standard/issues/701
  gem "rubocop-rake", "~> 0.6.0"
  # We are waiting to upgrade to >= 3.5 until standardrb compatibility with rubocop plugins is fixed:
  # https://github.com/standardrb/standard/issues/701
  gem "rubocop-rspec", "~> 3.10.2"
  gem "simplecov", "~> 1.3", ">= 1.3.2"
  gem "simplecov-console", "~> 0.9", ">= 0.9.5"
  gem "standard", "~> 1.57.0"
  gem "steep", "~> 2.1.0", platforms: :ruby
  gem "super_diff", "~> 0.19"
  gem "vcr", "~> 6.4", ">= 6.4.1"
end

# Documentation/website gems
group :site do
  gem "filewatcher", "~> 3.0", ">= 3.0.1"

  # These are all restricted to MRI because they're only used for doc/site generation (which
  # never runs on JRuby). Notably, `irb` and `yard-markdown` transitively depend on `rdoc`, which
  # as of rdoc 8.0 depends on `rbs`. `rbs` has a C native extension that fails to compile on JRuby,
  # so allowing these onto JRuby breaks `bundle install` there.
  platforms :ruby do
    gem "html-proofer", "~> 5.2", ">= 5.2.3"
    gem "jekyll", "~> 4.4", ">= 4.4.1"
    gem "redcarpet", "~> 3.6", ">= 3.6.1"
    gem "yard", "~> 0.9", ">= 0.9.45"
    gem "yard-doctest", "~> 0.1", ">= 0.1.17"
    gem "yard-markdown", "~> 0.10"
    # Pin to a GitHub SHA until Ruby 4.1 support has been released: `eventmachine` 1.2.7 (used by `jekyll`
    # via `em-websocket`) fails to compile on Ruby 4.1.
    gem "eventmachine", github: "eventmachine/eventmachine", ref: "e4f55083c576148e97c50cfdb6714b32eff224f6"
    gem "irb", "~> 1.19" # Needed for yard on Ruby 4.0
  end

  # Pull in a YAML syntax highlighting fix so that our JSON schemas render correctly at the website:
  # https://github.com/rouge-ruby/rouge/pull/2156
  #
  # TODO: switch back to a release version once that fix is merged and released.
  gem "rouge", github: "myronmarston/rouge", ref: "12c0da6aa98e0d0a0762c47103b64290c88620a1"
end

# Since this file gets symlinked both at the repo root and into each Gem directory, we have
# to dynamically detect the repo root, by looking for one of the subdirs at the root.
repo_root = ::Pathname.new(__dir__).ascend.find { |dir| ::Dir.exist?("#{dir}/elasticgraph-support") }.to_s

# Identify the gems that live in the ElasticGraph repository.
gems_in_this_repo = ::Dir.glob("#{repo_root}/*/*.gemspec").map do |gemspec|
  ::File.basename(::File.dirname(gemspec))
end.to_set

# This file is symlinked from the repo root into each gem directory. To detect which case we're in,
# we can compare the current directory to the repo root.
if repo_root == __dir__
  require_relative "elasticgraph-support/lib/elastic_graph/version"

  # Depend on each ElasticGraph gem in the repo.
  # Use absolute paths for JRuby compatibility (JRuby resolves `path:` relative to cwd, not Gemfile)
  gems_in_this_repo.map do |name|
    gem name, ::ElasticGraph::VERSION, path: "#{repo_root}/#{name}"
  end
else
  # Otherwise, we just load the local `.gemspec` file in the current directory.
  gemspec

  # After loading the gemspec, we want to explicitly tell bundler where to find each of the ElasticGraph
  # gems that live in this repository. Otherwise, it will try to look in system gems or on a remote
  # gemserver for them.
  #
  # Bundler stores all loaded gemspecs in `@gemspecs` so here we get the gemspec that was just loaded
  if (loaded_gemspec = @gemspecs.last)

    # This set will keep track of which gems have been registered so far, so we never register an
    # ElasticGraph gem more than once.
    registered_gems = ::Set.new

    register_gemspec_gems_with_path = lambda do |deps|
      deps.each do |dep|
        next unless gems_in_this_repo.include?(dep.name) && !registered_gems.include?(dep.name)

        dep_path = "#{repo_root}/#{dep.name}"
        gem dep.name, path: dep_path

        # record the fact that this gem has been registered so that we don't try calling `gem` for it again.
        registered_gems << dep.name

        # Finally, load the gemspec and recursively apply this process to its runtime dependencies.
        # Notably, we avoid using `.dependencies` because we do not want development dependencies to
        # be registered as part of this.
        runtime_dependencies = ::Bundler.load_gemspec("#{dep_path}/#{dep.name}.gemspec").runtime_dependencies
        register_gemspec_gems_with_path.call(runtime_dependencies)
      end
    end

    # Ensure that the recursive lambda above doesn't try to re-register the loaded gemspec's gem.
    registered_gems << loaded_gemspec.name

    # Here we begin the process of registering the ElasticGraph gems we need to include in the current
    # bundle. We use `loaded_gemspec.dependencies` to include development and runtime dependencies.
    # For the "outer" gem identified by our loaded gemspec, we need the bundle to include both its
    # runtime and development dependencies. In contrast, when we recurse, we only look at runtime
    # dependencies. We are ok with transitive runtime dependencies being pulled in but we don't want
    # transitive development dependencies.
    register_gemspec_gems_with_path.call(loaded_gemspec.dependencies)
  end
end

# `tmp` and `log` are git-ignored but many of our build tasks and scripts expect them to exist.
# We create them here since `Gemfile` evaluation happens before anything else.
require "fileutils"
::FileUtils.mkdir_p("#{repo_root}/log")
::FileUtils.mkdir_p("#{repo_root}/tmp")
