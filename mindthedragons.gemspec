# frozen_string_literal: true

require_relative "lib/mindthedragons/version"

Gem::Specification.new do |spec|
  spec.name = "mindthedragons"
  spec.version = MindTheDragons::VERSION
  spec.authors = ["Mind the Dragons"]
  spec.summary = "The Mind the Dragons Hatchling for Ruby. It shows the owner of an MCP server how AI apps use its tools."
  spec.description = "One line in an MCP server written in Ruby: a Rack middleware for a server on the web, one call for a server over " \
                     "standard input and output, and one call for a fast-mcp server. It has no dependencies, never slows or breaks a " \
                     "tool call, and sends no input values and nothing a tool sent back unless you turn that on."
  spec.homepage = "https://mindthedragons.com"
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.1"

  spec.metadata = {
    "homepage_uri" => spec.homepage,
    "source_code_uri" => "https://github.com/mind-the-dragons/mindthedragons-ruby",
    "bug_tracker_uri" => "https://github.com/mind-the-dragons/mindthedragons-ruby/issues",
    "changelog_uri" => "https://github.com/mind-the-dragons/mindthedragons-ruby/blob/main/CHANGELOG.md",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir["lib/**/*.rb"] + %w[README.md CHANGELOG.md LICENSE].select { |name| File.exist?(name) }
  spec.require_paths = ["lib"]
end
