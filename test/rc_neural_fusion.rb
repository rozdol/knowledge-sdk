# frozen_string_literal: true

# Fixed synthetic corpus only. Never read or encode a Vault.
require_relative "../lib/knowledge_graph"

rows = File.readlines(File.join(__dir__, "rc_corpus.tsv"), chomp: true).map { |line| line.split("\t") }
ranker = KnowledgeSDK::SemanticIndex::Ranking
orders = JSON.parse(STDIN.read)
raise unless orders.size == rows.size
chunks = {}
rows.flat_map { |row| row.last(2) }.each_with_index do |line, i|
  id = format("doc%03d", i)
  chunks[i] = [id, Digest::SHA256.hexdigest(line), line, "Notes/#{id}.md"]
end
ranks = rows.each_with_index.map do |row, i|
  order = orders.fetch(i)
  raise unless order.size <= 50 && order.uniq == order
  candidates = order.map { |key| { id: chunks.fetch(key).first, chunk: key } }
  lexical = ranker.lexical(row[2], chunks)
  result = ranker.combine(chunks, lexical, candidates, 10)
  rank = result.index { |hit| hit[:id] == chunks[2 * i].first }
  rank && rank + 1
end
puts JSON.generate(mode: "MiniLM + RRF", ranks: ranks)
