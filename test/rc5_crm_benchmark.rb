# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/knowledge_graph"

$stdout.sync = true
Open3.singleton_class.prepend(Module.new do
  def capture3(*args)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    super
  ensure
    Thread.current[:validator_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end
end)
Dir.mktmpdir("rc5-crm") do |dir|
  root = Pathname.new(dir)
  root.join("Notes/nested").mkpath
  800.times do |i|
    root.join("Notes/nested/#{i}.md").write(<<~MD)
      ---
      sequence: #{i}
      name: Synthetic #{i}
      created_at: 2026-07-29T10:00:00+03:00
      tags: [one, two, three]
      aliases: [alpha, beta]
      sensitivity: normal
      ---
      # Synthetic
    MD
  end
  context = Struct.new(:transaction)
  validators = %w[full reuse].map do |mode|
    validator = KnowledgeGraph::ExternalValidator.new(
      vault_root: root, validator_path: KnowledgeSDK.root.join("validators/personal_crm/validate_vault.rb")
    )
    validator.instance_variable_set(:@crm, nil) if mode == "full"
    [mode, validator]
  end.to_h
  series = { "full" => [], "reuse" => [] }
  child = { "full" => [], "reuse" => [] }
  (%w[full reuse] + %w[full reuse reuse full] * 10).each_with_index do |mode, iteration|
    tx = KnowledgeGraph::Transaction.new(vault_root: root)
    tx.write("Notes/nested/0.md", "---\nnumber: #{iteration}\n---\n# Changed")
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    raise unless validators.fetch(mode).call(context.new(tx))
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    series.fetch(mode) << elapsed if iteration >= 2
    process = Thread.current[:validator_seconds]
    child.fetch(mode) << process if iteration >= 2
    puts JSON.generate(mode: mode, iteration: iteration, seconds: elapsed, child: process)
  end
  puts JSON.generate(total: series.transform_values { |v| v.sort.values_at(9, 18, 19) },
    child: child.transform_values { |v| v.sort.values_at(9, 18, 19) })
end
