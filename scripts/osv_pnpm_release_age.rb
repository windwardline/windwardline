# frozen_string_literal: true

require "yaml"

# Prints the pnpm minimumReleaseAge a repository declares: from
# DIR/pnpm-workspace.yaml, else minimum-release-age in DIR/.npmrc, else
# "unset". A YAML integer prints as digits; any other YAML value prints
# inspected, so the caller's digits-only check refuses it. Exits 1 with the
# reason on stderr when a file is a symlink or cannot be parsed. Stdlib only.
module OsvPnpmReleaseAge
  class Unreadable < StandardError; end

  module_function

  def value(dir)
    from_workspace(File.join(dir, "pnpm-workspace.yaml")) ||
      from_npmrc(File.join(dir, ".npmrc")) ||
      "unset"
  end

  def from_workspace(path)
    return nil unless present?(path)

    doc = YAML.safe_load(File.read(path, mode: "r:UTF-8"))
    return nil unless doc.is_a?(Hash) && doc.key?("minimumReleaseAge")

    age = doc["minimumReleaseAge"]
    age.is_a?(Integer) ? age.to_s : age.inspect
  rescue Psych::Exception => e
    raise Unreadable, "pnpm-workspace.yaml: #{e.message}"
  end

  # npm's ini format: the last assignment wins; `;` and `#` start comments.
  def from_npmrc(path)
    return nil unless present?(path)

    found = nil
    File.foreach(path, mode: "r:UTF-8") do |line|
      next if line.lstrip.start_with?(";", "#")

      match = /\A\s*minimum-release-age\s*=\s*(.*?)\s*\z/.match(line)
      found = match[1] if match
    end
    found
  end

  # A symlinked settings file would read its target, which may lie outside
  # the clone.
  def present?(path)
    raise Unreadable, "#{File.basename(path)} is a symlink" if File.symlink?(path)

    File.file?(path)
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    abort "usage: osv_pnpm_release_age.rb DIR" unless ARGV.length == 1
    puts OsvPnpmReleaseAge.value(ARGV[0])
  rescue OsvPnpmReleaseAge::Unreadable, SystemCallError => e
    warn e.message
    exit 1
  end
end
