# frozen_string_literal: true

require_relative "test_helper"
require "timeout"

class RC4InventoryTest < Minitest::Test
  def test_directory_replaced_by_fifo_does_not_hang_the_writer
    skip unless File.respond_to?(:mkfifo) && defined?(File::NONBLOCK)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Notes")
      File.mkfifo(path, 0600)
      Timeout.timeout(2) do
        assert_raises(KnowledgeGraph::TransactionError, SystemCallError) do
          KnowledgeGraph::ExternalValidator::NoteInventory.signature(path)
        end
      end
    end
  end
end
