# frozen_string_literal: true

# Build from an isolated copy of the exact gemspec allowlists. No checkout version change.
require "rubygems"
require "fileutils"
require "tmpdir"
require "digest"
require "json"

version = "18.1.0.rc6.2.1"
root = File.realpath(File.expand_path("..", __dir__))
output = File.expand_path(ARGV.fetch(0))
Dir.mkdir(output, 0o700)
Dir.mktmpdir do |stage|
  packages = [[".", "knowledge-sdk.gemspec"], ["optional/dashboard", "knowledge-sdk-dashboard.gemspec"]]
  sources = {}
  packages.each do |relative, gemspec|
    Dir.chdir(File.join(root, relative)) do
      spec = Gem::Specification.load(gemspec)
      (spec.files + [gemspec]).each do |file|
        path = File.expand_path(file)
        raise "untrusted input" unless path.start_with?(root + "/") && File.realpath(path) == path && File.file?(path)

        name = path.delete_prefix(root + "/")
        dest = File.join(stage, name)
        FileUtils.mkdir_p(File.dirname(dest))
        FileUtils.cp(path, dest, preserve: true)
        sources[name] = Digest::SHA256.file(dest).hexdigest
      end
    end
  end
  File.write(File.join(stage, "VERSION"), version + "\n")
  sources["VERSION"] = Digest::SHA256.file(File.join(stage, "VERSION")).hexdigest
  packages.each do |relative, gemspec|
    Dir.chdir(File.join(stage, relative)) do
      raise "build failed" unless system(RbConfig.ruby, "-S", "gem", "build", gemspec)
      gem = Dir.glob("*-#{version}.gem").fetch(0)
      FileUtils.mv(gem, output)
    end
  end
  File.write(File.join(output, "sources.json"), JSON.pretty_generate(sources.sort.to_h) + "\n")
end
Dir.chdir(output) do
  File.write("SHA256SUMS", Dir.children(".").sort.map { |f| "#{Digest::SHA256.file(f).hexdigest}  #{f}\n" }.join)
end
