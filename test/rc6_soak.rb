# frozen_string_literal: true

require "rbconfig"

abort "usage: rc6_soak.rb --two-hours | --burst" unless [%w[--two-hours], %w[--burst]].include?(ARGV)
# Explicit per-worker configuration. Never tune GC globally inside the SDK.
env = { "KG_VAULT" => nil, "KG_CONFIG" => nil, "KG_DATASET_DB" => nil, "KG_RC4_SAMPLE_GC" => nil,
  "RUBY_GC_HEAP_GROWTH_FACTOR" => "1.1", "RUBY_GC_HEAP_OLDOBJECT_LIMIT_FACTOR" => "1.2",
  "RUBY_GC_MALLOC_LIMIT_MAX" => "33554432", "KG_RC6_SNAPSHOT" => "1", "KG_RC5_LONG" => "1",
  "KG_RC6_HOURS" => ARGV.first == "--two-hours" ? "2" : nil }
exec(env, RbConfig.ruby, File.join(__dir__, "rc4_soak.rb"))
