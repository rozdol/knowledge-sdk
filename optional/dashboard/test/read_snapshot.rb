# frozen_string_literal: true
require "digest"
require "json"
require "sqlite3"

# Test-only logical snapshot includes committed WAL rows, schema, indexes and
# engine version. Main-file hashes alone cannot prove SQLite nonmutation.
module DashboardReadSnapshot
  def self.capture(root, database_path: nil, digest_database: false)
    root = File.realpath(root)
    database_path = File.realpath(database_path) if database_path && File.file?(database_path)
    files = Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).select { |p| File.file?(p) }
    excluded = database_path ? [database_path, database_path + "-wal", database_path + "-shm"] : []
    {
      "files" => files.reject { |p| excluded.include?(p) }.sort.to_h { |p| [p.delete_prefix(root), Digest::SHA256.file(p).hexdigest] },
      "directories" => Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).select { |p| File.directory?(p) }.map { |p| p.delete_prefix(root) }.sort,
      "database" => digest_database ? logical_digest(database_path) : logical(database_path)
    }
  end

  # Same complete logical snapshot, retained compactly during performance runs.
  # Never leave a second full copy of all source rows alive in the measured host.
  def self.logical_digest(path)
    snapshot = logical(path)
    return nil unless snapshot
    { "version" => snapshot.fetch("version"),
      "rows" => snapshot.fetch("rows").transform_values(&:length),
      "sha256" => Digest::SHA256.hexdigest(JSON.generate(snapshot)) }
  end

  def self.logical(path)
    return nil unless path && File.file?(path)
    db = SQLite3::Database.new(path, flags: SQLite3::Constants::Open::READONLY)
    db.execute("PRAGMA query_only = ON")
    snapshot = nil
    db.transaction do
      schema = db.execute("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
      tables = schema.select { |row| row[0] == "table" }.map { |row| row[1] }
      snapshot = { "version" => db.get_first_value("PRAGMA user_version"), "schema" => schema,
        "rows" => tables.to_h { |name| [name, db.execute('SELECT * FROM "' + name.gsub('"', '""') + '"').sort_by { |row| JSON.generate(row) }] } }
    end
    snapshot
  ensure
    db.close if db
  end
end
