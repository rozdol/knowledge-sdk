# frozen_string_literal: true

module StructuredDataset
  # Read-only adapter for complete report inputs. No caller-supplied SQL.
  module History
    PAGE = 10_000
    FINANCE_BOUND = 100_000

    def self.with_legacy_queries
      old = Thread.current[:kg_history_offset]
      Thread.current[:kg_history_offset] = true
      yield
    ensure
      Thread.current[:kg_history_offset] = old
    end

    def self.each_page(source, reference, columns: nil, owner_id: nil, finance: false, &block)
      legacy = Thread.current[:kg_history_offset]
      if !legacy && source.instance_of?(Engine) && !source.database.active_operation
        source = Reader.new(vault_root: source.database.vault_root, database_path: source.database.path)
      end
      if !legacy && source.is_a?(Reader) && source.method(:query).owner == Reader
        return source.each_history_page(reference, columns: columns, owner_id: owner_id, finance: finance, &block)
      end

      # In-memory policy-filtered Finance rows and existing injected adapters.
      offset = 0
      loop do
        options = { order: "row_id:asc", limit: PAGE, offset: offset }
        options[:columns] = columns if columns
        page = source.query(reference, **options)
        yield page
        break if page.size < PAGE
        offset += PAGE
        raise StorageUnavailable, "finance_replay_bound_reached" if finance && offset >= FINANCE_BOUND
      end
    end

    def each_history_page(reference, columns: nil, owner_id: nil, finance: false)
      if columns && !Array(columns).include?("row_id")
        raise InvalidQuery, "history projections require row_id"
      end
      with_consistent_read do
        _, storage, definition = resolve(reference)
        table = storage.fetch("table_name")
        quoted = database.quote_identifier(table)
        with_read_source do |connection|
          # v18 refuses the tenth complete page, even for one selected owner.
          if finance && connection.get_first_value("SELECT COUNT(*) FROM #{quoted}").to_i >= FINANCE_BOUND
            raise StorageUnavailable, "finance_replay_bound_reached"
          end
          cursor = nil
          loop do
            selection = Query.new(database: database, definition: definition, table_name: table,
                                  order: "row_id:asc", limit: PAGE, columns: columns,
                                  after_row_id: cursor, owner_id: owner_id)
            page = connection.execute(selection.sql, selection.binds).map { |row| definition.decode_row(row) }
            page.each do |row|
              id = row["row_id"]
              raise StorageUnavailable, "dataset_storage_invalid" unless id.is_a?(String) && (!cursor || id > cursor)
              cursor = id
            end
            cursor = cursor.dup if cursor
            full = page.length == PAGE
            yield page
            break unless full
          end
        end
      end
    end
  end
end
