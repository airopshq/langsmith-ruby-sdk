# frozen_string_literal: true

require "date"
require_relative "../../lib/langsmith/version"

version = Langsmith::VERSION
abort "Expected a major.minor.patch version, got #{version}" unless /\A\d+\.\d+\.\d+\z/.match?(version)

part = %w[major minor patch].index(ARGV.fetch(0))
abort "Choose major, minor, or patch" unless part

segments = version.split(".").map(&:to_i)
segments[part] += 1
segments.fill(0, (part + 1)..2)
next_version = segments.join(".")

version_path = "lib/langsmith/version.rb"
lock_path = "Gemfile.lock"
changelog_path = "CHANGELOG.md"
version_file = File.read(version_path)
lockfile = File.read(lock_path)
changelog = File.read(changelog_path)
locked_version = "    langsmith-sdk (#{version})\n"
unreleased = "## [Unreleased]\n"
comparison_base = "https://github.com/airopshq/langsmith-ruby-sdk/compare"
comparison_link = "[Unreleased]: #{comparison_base}/v#{version}...HEAD"

abort "Could not update #{version_path}" unless
  version_file.sub!(%(VERSION = "#{version}"), %(VERSION = "#{next_version}"))
abort "Gemfile.lock does not match #{version}" unless
  lockfile.sub!(locked_version, "    langsmith-sdk (#{next_version})\n")
abort "Missing Unreleased changelog header" unless
  changelog.sub!(unreleased, "#{unreleased}\n## [#{next_version}] - #{Date.today}\n")

next_comparison = "[Unreleased]: #{comparison_base}/v#{next_version}...HEAD"
release_comparison = "[#{next_version}]: #{comparison_base}/v#{version}...v#{next_version}"
abort "Missing Unreleased comparison link for #{version}" unless
  changelog.sub!(comparison_link, "#{next_comparison}\n#{release_comparison}")

File.write(version_path, version_file)
File.write(lock_path, lockfile)
File.write(changelog_path, changelog)

puts next_version
