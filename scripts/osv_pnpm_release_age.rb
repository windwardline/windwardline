# frozen_string_literal: true

# pnpm's 7-day soak, read from the repository rather than trusted.
#
#   osv_pnpm_release_age.rb settings CLONE LOCKDIR
#       The settings that govern the lockfile in LOCKDIR (relative to CLONE):
#       the nearest pnpm-workspace.yaml at or above LOCKDIR inside CLONE, and
#       .npmrc in that same workspace root (LOCKDIR itself when no workspace
#       file exists). Prints {"root", "age", "age_ok", "exclude"}. `age` is
#       minimumReleaseAge from the workspace file, else minimum-release-age
#       from .npmrc, else "unset"; `age_ok` is true only for a plain decimal
#       scalar. `exclude` is minimumReleaseAgeExclude and
#       minimum-release-age-exclude together.
#   osv_pnpm_release_age.rb exempt BEFORE AFTER EXCLUDE_JSON
#       Prints, one per line, each package changed or added between two
#       pnpm-lock.yaml files that an exclude entry exempts at its new version.
#
# Exits 1 with the reason on stderr when a settings file is a symlink, a
# setting has an unreadable shape, or a file cannot be parsed. Stdlib only.

require "json"
require "psych"
require_relative "osv_lockfile_diff"

module OsvPnpmReleaseAge
  class Unreadable < StandardError; end

  WORKSPACE = "pnpm-workspace.yaml"
  AGE_KEY = "minimumReleaseAge"
  EXCLUDE_KEY = "minimumReleaseAgeExclude"
  DECIMAL = /\A(0|[1-9][0-9]*)\z/

  module_function

  def settings(clone, lockdir)
    clone = File.realpath(clone)
    dir = File.expand_path(lockdir, clone)
    raise Unreadable, "#{lockdir} is outside the clone" unless dir == clone || dir.start_with?("#{clone}/")

    root = workspace_root(clone, dir)
    ws = root ? from_workspace(File.join(root, WORKSPACE)) : {}
    root ||= dir
    rc = from_npmrc(File.join(root, ".npmrc"))
    age, ok = ws[:age] || rc[:age] || ["unset", false]
    {
      root: root == clone ? "." : root.delete_prefix("#{clone}/"),
      age: age,
      age_ok: ok,
      exclude: ((ws[:exclude] || []) + (rc[:exclude] || [])).uniq
    }
  end

  # The nearest directory at or above dir, up to clone, holding the
  # workspace file.
  def workspace_root(clone, dir)
    loop do
      return dir if present?(File.join(dir, WORKSPACE))
      return nil if dir == clone

      dir = File.dirname(dir)
    end
  end

  # A symlinked settings file would read its target, which may lie outside
  # the clone.
  def present?(path)
    raise Unreadable, "#{File.basename(path)} is a symlink" if File.symlink?(path)

    File.file?(path)
  end

  # Reads the YAML node tree, not loaded values, so the shape of each setting
  # is visible: only a plain decimal scalar is an age. Merge keys, aliases,
  # anchors, tags, quoting, octal, floats and sexagesimal are all refused.
  def from_workspace(path)
    docs = Psych.parse_stream(File.read(path, mode: "r:UTF-8")).children
    raise Unreadable, "#{WORKSPACE} holds #{docs.length} documents" if docs.length > 1
    return {} if docs.empty? || docs[0].root.nil?

    map = docs[0].root
    raise Unreadable, "#{WORKSPACE} is not a mapping" unless map.is_a?(Psych::Nodes::Mapping)

    pairs = map.children.each_slice(2).to_a
    keys = pairs.map { |k, _| k.is_a?(Psych::Nodes::Scalar) ? k.value : nil }
    raise Unreadable, "#{WORKSPACE} uses a merge key or a non-scalar key" if keys.include?(nil) || keys.include?("<<")

    out = {}
    pairs.each do |k, v|
      next unless [AGE_KEY, EXCLUDE_KEY].include?(k.value)
      raise Unreadable, "#{WORKSPACE} sets #{k.value} twice" if out.key?(k.value)

      out[k.value] = v
    end
    result = {}
    result[:age] = age_of(out[AGE_KEY]) if out.key?(AGE_KEY)
    result[:exclude] = exclude_of(out[EXCLUDE_KEY]) if out.key?(EXCLUDE_KEY)
    result
  rescue Psych::Exception => e
    raise Unreadable, "#{WORKSPACE}: #{e.message}"
  end

  def age_of(node)
    return ["*#{node.anchor}", false] if node.is_a?(Psych::Nodes::Alias)
    return ["<#{node.class.name.split('::').last.downcase}>", false] unless node.is_a?(Psych::Nodes::Scalar)

    plain = node.style == Psych::Nodes::Scalar::PLAIN && node.anchor.nil? && node.tag.nil?
    shown = plain ? node.value : node.value.inspect
    shown = "&#{node.anchor} #{shown}" if node.anchor
    shown = "#{node.tag} #{shown}" if node.tag
    [shown, plain && DECIMAL.match?(node.value)]
  end

  def exclude_of(node)
    ok = node.is_a?(Psych::Nodes::Sequence) && node.anchor.nil? &&
         node.children.all? { |c| c.is_a?(Psych::Nodes::Scalar) && c.anchor.nil? && c.tag.nil? }
    raise Unreadable, "#{EXCLUDE_KEY} is not a list of package names" unless ok

    node.children.map(&:value)
  end

  # Fail closed: any .npmrc line whose key, lowercased and stripped of `-`,
  # `_` and `[]`, contains minimumreleaseage is release-age config, and it is
  # read only in the two plain spellings below with a plain value. Quotes,
  # `${`, inline `;` or `#`, camelCase and every other spelling are refused,
  # because npm, pnpm and this parser would otherwise read them differently.
  # An error names the line and the key, never the value.
  NPMRC_AGE = "minimum-release-age"
  NPMRC_EXCLUDE = /\Aminimum-release-age-exclude(\[\])?\z/
  NPMRC_AGE_VALUE = /\A[0-9]+\z/
  NPMRC_EXCLUDE_ITEM = %r{\A(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9*][a-z0-9._*-]*(@[^\s,]+)?\z}
  # The ini format splits lines on [\r\n]+, so a bare carriage return could
  # hide a key behind a comment, and a section scopes the keys under it. ini
  # also trims JavaScript whitespace (U+00A0, U+3000, the BOM and more), which
  # Ruby's \s and strip do not. All three are refused rather than emulated:
  # the file must be ASCII before any line is read.
  NPMRC_SECTION = /\A\s*\[.*\]\s*\z/

  def from_npmrc(path)
    return {} unless present?(path)

    bytes = File.binread(path)
    raise Unreadable, ".npmrc contains non-ASCII characters; refusing to parse" unless bytes.ascii_only?

    text = bytes.force_encoding(Encoding::UTF_8)
    raise Unreadable, ".npmrc contains a carriage return; refusing to parse" if text.include?("\r")

    result = {}
    text.each_line.with_index(1) do |line, n|
      if NPMRC_SECTION.match?(line) || line.lstrip.start_with?("[")
        raise Unreadable, ".npmrc has an ini section header; refusing to parse"
      end
      next if line.lstrip.start_with?(";", "#")

      key, sep, value = line.partition("=")
      key = key.strip
      next unless key.downcase.delete("-_[]").include?("minimumreleaseage")

      refuse = ->(why) { raise Unreadable, ".npmrc line #{n}: #{why} for key #{key.inspect}" }
      refuse.call("no plain value") if sep.empty?
      value = value.strip
      if key == NPMRC_AGE
        refuse.call("age is not plain digits") unless NPMRC_AGE_VALUE.match?(value)
        result[:age] = [value, DECIMAL.match?(value)]
      elsif NPMRC_EXCLUDE.match?(key)
        items = value.split(/[\s,]+/).reject(&:empty?)
        refuse.call("exclude entry is not a plain package name") unless items.all? { |i| NPMRC_EXCLUDE_ITEM.match?(i) }
        (result[:exclude] ||= []).concat(items)
      else
        refuse.call("unrecognised release-age key")
      end
    end
    result
  end

  EXACT_VERSION = /\A\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?\z/

  # A lambda telling whether an entry exempts NAME at VERSION. `*` and `?` are
  # the only wildcards. A plain name listing exact versions (`name@1.2.3 ||
  # 1.2.4`) exempts those alone, as pnpm reads it. Any other version part, and
  # a version that is not plain semver, counts as exempting every version, so
  # an unread shape goes to a person.
  def matcher(entry)
    at = entry.rindex("@")
    name, spec = at&.positive? ? [entry[0...at], entry[(at + 1)..]] : [entry, nil]
    re = Regexp.new("\\A#{Regexp.escape(name).gsub('\*', '.*').gsub('\?', '.')}\\z")
    versions = spec.to_s.split("||", -1).map(&:strip)
    exact = versions.any? && !name.match?(/[*?]/) && versions.all? { |v| EXACT_VERSION.match?(v) }
    versions = versions.map { |v| v.sub(/\+.*/, "") }
    lambda do |n, v|
      re.match?(n) && (!exact || !EXACT_VERSION.match?(v) || versions.include?(v.sub(/\+.*/, "")))
    end
  end

  def name_and_version(key)
    name = OsvLockfileDiff.pnpm_name(key)
    [name, key.sub(%r{\A/}, "").sub(/\(.*\z/, "").delete_prefix("#{name}@")]
  end

  def exempt(before_path, after_path, entries)
    before = OsvLockfileDiff.load("pnpm", before_path)
    after = OsvLockfileDiff.load("pnpm", after_path)
    changed = %w[packages snapshots].flat_map do |section|
      OsvLockfileDiff.changed_keys(before[section], after[section]).map { |k| name_and_version(k) }
    end
    matchers = entries.map { |e| matcher(e) }
    changed.select { |n, v| matchers.any? { |m| m.call(n, v) } }.map(&:first).uniq.sort
  rescue OsvLockfileDiff::Unreadable => e
    raise Unreadable, e.message
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    case ARGV[0]
    when "settings"
      abort "usage: osv_pnpm_release_age.rb settings CLONE LOCKDIR" unless ARGV.length == 3
      puts JSON.generate(OsvPnpmReleaseAge.settings(ARGV[1], ARGV[2]))
    when "exempt"
      abort "usage: osv_pnpm_release_age.rb exempt BEFORE AFTER EXCLUDE_JSON" unless ARGV.length == 4
      entries = JSON.parse(ARGV[3])
      raise OsvPnpmReleaseAge::Unreadable, "exclude list is not an array of strings" unless entries.is_a?(Array) && entries.all?(String)

      OsvPnpmReleaseAge.exempt(ARGV[1], ARGV[2], entries).each { |n| puts n }
    else
      abort "usage: osv_pnpm_release_age.rb settings CLONE LOCKDIR | exempt BEFORE AFTER EXCLUDE_JSON"
    end
  rescue OsvPnpmReleaseAge::Unreadable, JSON::ParserError, SystemCallError => e
    warn e.message
    exit 1
  end
end
