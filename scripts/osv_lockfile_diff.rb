# frozen_string_literal: true

# Compares a lockfile before and after the OSV sweeper's update and refuses any
# change the update had no business making (spec "Calls made after the builder
# check": tool version and churn).
#
#   osv_lockfile_diff.rb --kind npm|pnpm --before FILE --after FILE --allow a,b
#
# Passes when lockfileVersion is unchanged, every changed or added entry comes
# from https://registry.npmjs.org/, and every changed or added package entry is
# a package named in --allow, or a package newly added as a dependency
# of an allowed entry (transitively), or, in npm, an existing package whose
# declared range an allowed entry changed (transitively), or, in npm, an
# existing package purely refreshed (version, resolved, integrity only; plain
# x.y.z, never lower) inside
# an unchanged range that only allowed entries load (the root and workspaces count as loaders), or an existing entry whose only change is
# a dependency edge to a package named in --allow (a pnpm snapshot records its
# dependencies' resolved versions, so bumping a transitive package rewrites its
# parent). Every other section must be identical.
# Removed entries pass: a removal adds no code.
#
# npm reads the `packages` map of lockfileVersion 2 and 3. The legacy v2
# `dependencies` tree is derived from `packages` by npm 7 and later, which is
# what writes these files, so it is not compared.
#
# Exit 0 pass, 1 offending entries (each named on stderr), 2 usage or
# unreadable input.

require "json"
require "psych"

Encoding.default_external = Encoding::UTF_8

module OsvLockfileDiff
  class Unreadable < StandardError; end

  DEP_KEYS = %w[dependencies optionalDependencies peerDependencies].freeze
  REGISTRY = "https://registry.npmjs.org/"

  module_function

  def load(kind, path)
    text = File.read(path)
    data = kind == "npm" ? JSON.parse(text) : Psych.safe_load(text)
    raise Unreadable, "#{path}: not a mapping" unless data.is_a?(Hash)

    data
  rescue JSON::ParserError, Psych::Exception, SystemCallError => e
    raise Unreadable, "#{path}: #{e.message}"
  end

  # node_modules/a/node_modules/@s/b -> @s/b; a workspace path or "" -> nil.
  def npm_name(key)
    idx = key.rindex("node_modules/")
    idx && key[(idx + "node_modules/".length)..]
  end

  # /name@1.0.0, name@1.0.0(peer@2.0.0), @s/name@1.0.0 -> name or @s/name.
  def pnpm_name(key)
    bare = key.sub(%r{\A/}, "").sub(/\(.*\z/, "")
    at = bare.rindex("@")
    at && at.positive? ? bare[0...at] : bare
  end

  def changed_keys(before, after)
    before ||= {}
    after ||= {}
    after.keys.reject { |k| before.key?(k) && before[k] == after[k] }
  end

  # Entries are {label => [name, entry_hash, added?, before_hash]}. Allowed:
  # named in allow, or added and a dependency of an allowed entry, to a
  # fixpoint; or existing and changed only in edges to allowed names.
  # The PR merges unattended, so every changed entry must come from the public
  # registry: an npm `resolved` URL under it, or a pnpm `resolution` that is a
  # tarball under it or integrity alone (pnpm then resolves from the registry).
  def registry_url?(url)
    url.is_a?(String) && url.start_with?(REGISTRY)
  end

  def npm_source_ok?(entry)
    registry_url?(entry["resolved"])
  end

  def pnpm_source_ok?(resolution)
    return false unless resolution.is_a?(Hash)
    return registry_url?(resolution["tarball"]) if resolution.key?("tarball")

    resolution.keys == ["integrity"]
  end

  #
  # With INSTALLED (npm's after `packages` map, whose edges are declared
  # ranges), an existing entry is also allowed when an existing allowed
  # entry changed its range for it, and npm's lookup from that entry resolves
  # to this exact install location: the named package's new version demanded
  # the move (vite 8.3.4 -> 8.4.2 raised rolldown ~1.2.12 -> ~1.4.0,
  # 2026-12-16). An unchanged range demanded nothing, a newly added parent has
  # no earlier range to raise, and a same-named copy elsewhere in the tree is
  # not the one the parent loads, so each still offends. pnpm snapshot edges
  # are resolved versions, not ranges, so pnpm never takes this path.
  def offending_entries(changed, allow, installed: nil)
    allowed = changed.select { |_, (name, _, _)| allow.include?(name) }.keys
    loaded_by = installed ? npm_loaders(installed) : {}
    loop do
      wanted = allowed.flat_map { |l| DEP_KEYS.flat_map { |d| (changed[l][1][d] || {}).keys } }
      raised = installed ? allowed.flat_map { |l| raised_locations(l, changed[l], installed) } : []
      more = changed.select do |l, (name, entry, added, was)|
        next false if allowed.include?(l)
        next wanted.include?(name) if added

        raised.include?(l) || (refresh_only?(name, was, entry) && inside_subtree?(loaded_by[l], allowed))
      end.keys
      break if more.empty?

      allowed.concat(more)
    end
    changed.keys - allowed - changed.select { |_, (_, entry, added, was)| !added && edges_only?(was, entry, allow) }.keys
  end

  # A pure refresh: only version, resolved and integrity moved, so it gains no
  # dependency, install script or bin, and resolved is the registry's own
  # tarball for this exact name and version. CI and deploys run install
  # scripts, so anything more goes to a person.
  REFRESH_FIELDS = %w[version resolved integrity].freeze
  def refresh_only?(name, before, after)
    return false unless before.is_a?(Hash) && after.is_a?(Hash)
    return false unless (before.keys | after.keys).all? { |k| before[k] == after[k] || REFRESH_FIELDS.include?(k) }
    return false unless forward?(before["version"], after["version"])

    after["resolved"] == "#{REGISTRY}#{name}/-/#{name.split("/").last}-#{after["version"]}.tgz"
  end

  # True only when both are plain x.y.z and AFTER is not lower than BEFORE. The
  # --before cutoff can step a dependency back below one locked less than a
  # week ago; a prerelease or anything unparsed fails closed.
  def forward?(before, after)
    b, a = [before, after].map { |v| v.is_a?(String) && v.match?(/\A\d+\.\d+\.\d+\z/) ? v.split(".").map(&:to_i) : nil }
    !b.nil? && !a.nil? && (a <=> b) >= 0
  end

  # An existing npm entry npm refreshed inside an unchanged range is still the
  # fix's own business when every entry that loads it is already allowed: the
  # refresh reaches nothing the fix did not move (owner-ruled 2026-12-16). One
  # loader outside the allowed set, the root or a workspace included, refuses.
  def inside_subtree?(loaders, allowed)
    !loaders.nil? && !loaders.empty? && (loaders - allowed).empty?
  end

  # Install location => the entries whose edges npm resolves to it. The root
  # and workspaces load their devDependencies too, so those count as loaders.
  def npm_loaders(installed)
    installed.each_with_object({}) do |(key, entry), out|
      next unless entry.is_a?(Hash)

      (DEP_KEYS + ["devDependencies"]).each do |d|
        next unless entry[d].is_a?(Hash)

        entry[d].each_key do |name|
          loc = npm_resolve(key, name, installed)
          (out[loc] ||= []) << key if loc
        end
      end
    end
  end

  # Install locations of the dependencies whose declared range differs between
  # an existing entry's BEFORE and AFTER. An added entry raised nothing.
  def raised_locations(label, (_, after, added, before), installed)
    return [] if added || !before.is_a?(Hash)

    DEP_KEYS.flat_map do |d|
      was_deps = before[d].is_a?(Hash) ? before[d] : {}
      deps = after[d].is_a?(Hash) ? after[d] : {}
      deps.keys.select { |name| was_deps[name] != deps[name] }.map { |name| npm_resolve(label, name, installed) }.compact
    end
  end

  # npm's lookup: the nearest node_modules/NAME at or above PARENT's location.
  def npm_resolve(parent, name, installed)
    path = parent
    loop do
      candidate = path.empty? ? "node_modules/#{name}" : "#{path}/node_modules/#{name}"
      return candidate if installed.key?(candidate)
      return nil if path.empty?

      # Above the last node_modules (a workspace such as packages/web), Node
      # still walks every directory up to the root. Each step must shorten
      # PATH, so the walk ends.
      shorter = path.sub(%r{/?node_modules/(?:@[^/]+/)?[^/]+\z}, "")
      shorter = path.include?("/") ? File.dirname(path) : "" if shorter == path
      raise Unreadable, "npm lookup made no progress at #{path}" unless shorter.length < path.length

      path = shorter
    end
  end

  # True when BEFORE and AFTER differ only in DEP_KEYS edges, and every edge
  # that differs points at a package named in ALLOW.
  def edges_only?(before, after, allow)
    return false unless before.is_a?(Hash) && after.is_a?(Hash)
    return false unless before.reject { |k, _| DEP_KEYS.include?(k) } == after.reject { |k, _| DEP_KEYS.include?(k) }

    DEP_KEYS.all? do |d|
      b = before[d] || {}
      a = after[d] || {}
      return false unless b.is_a?(Hash) && a.is_a?(Hash)

      (b.keys | a.keys).all? { |dep| b[dep] == a[dep] || allow.include?(dep) }
    end
  end

  def npm(before, after, allow)
    offences = []
    bp = before["packages"]
    ap = after["packages"]
    raise Unreadable, "npm lockfile has no packages map" unless bp.is_a?(Hash) && ap.is_a?(Hash)

    changed = {}
    changed_keys(bp, ap).each do |key|
      name = npm_name(key)
      if name.nil?
        offences << "#{key.empty? ? '<root>' : key}: workspace entry changed"
      else
        changed[key] = [name, ap[key].is_a?(Hash) ? ap[key] : {}, !bp.key?(key), bp[key]]
        offences << "#{key}: not resolved from #{REGISTRY}" unless npm_source_ok?(changed[key][1])
      end
    end
    offences.concat(offending_entries(changed, allow, installed: ap).map { |k| "#{k}: changed, not a named package or its new dependency" })
    offences + other_sections(before, after, %w[packages dependencies])
  end

  def pnpm(before, after, allow)
    offences = []
    changed = {}
    %w[packages snapshots].each do |section|
      a = after[section] || {}
      changed_keys(before[section], a).each do |key|
        entry = a[key].is_a?(Hash) ? a[key] : {}
        changed["#{section}/#{key}"] = [pnpm_name(key), entry, !(before[section] || {}).key?(key), (before[section] || {})[key]]
        if section == "packages" && !pnpm_source_ok?(entry["resolution"])
          offences << "packages/#{key}: not resolved from #{REGISTRY}"
        end
      end
    end
    offences.concat(offending_entries(changed, allow).map { |k| "#{k}: changed, not a named package or its new dependency" })

    bi = before["importers"] || {}
    ai = after["importers"] || {}
    (bi.keys | ai.keys).each do |imp|
      b = bi[imp] || {}
      a = ai[imp] || {}
      (b.keys | a.keys).each do |field|
        if DEP_KEYS.include?(field) || field == "devDependencies"
          bd = b[field] || {}
          ad = a[field] || {}
          (bd.keys | ad.keys).each do |dep|
            next if bd[dep] == ad[dep] || allow.include?(dep)

            offences << "importers/#{imp}/#{field}/#{dep}: changed, not a named package"
          end
        elsif b[field] != a[field]
          offences << "importers/#{imp}/#{field}: changed"
        end
      end
    end
    offences + other_sections(before, after, %w[packages snapshots importers])
  end

  # Every top-level key not compared entry by entry must be identical.
  def other_sections(before, after, compared)
    ((before.keys | after.keys) - compared - ["lockfileVersion"])
      .reject { |k| before[k] == after[k] }
      .map { |k| "#{k}: changed" }
  end

  def offences(kind, before, after, allow)
    offences = []
    offences << "lockfileVersion: #{before['lockfileVersion'].inspect} -> #{after['lockfileVersion'].inspect}" if before["lockfileVersion"] != after["lockfileVersion"]
    offences + (kind == "npm" ? npm(before, after, allow) : pnpm(before, after, allow))
  end

  def parse_args(argv)
    opts = {}
    until argv.empty?
      flag = argv.shift
      raise Unreadable, "unknown argument #{flag}" unless %w[--kind --before --after --allow].include?(flag)
      raise Unreadable, "#{flag} needs a value" if argv.empty?

      opts[flag.delete_prefix("--")] = argv.shift
    end
    raise Unreadable, "--kind must be npm or pnpm" unless %w[npm pnpm].include?(opts["kind"])
    raise Unreadable, "--before, --after and --allow are required" unless opts["before"] && opts["after"] && opts["allow"]

    allow = opts["allow"].split(",").map(&:strip).reject(&:empty?)
    raise Unreadable, "--allow names no package" if allow.empty?

    [opts["kind"], opts["before"], opts["after"], allow]
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    kind, before, after, allow = OsvLockfileDiff.parse_args(ARGV.dup)
    found = OsvLockfileDiff.offences(kind, OsvLockfileDiff.load(kind, before), OsvLockfileDiff.load(kind, after), allow)
    found.each { |o| warn "osv_lockfile_diff: #{o}" }
    exit(found.empty? ? 0 : 1)
  rescue OsvLockfileDiff::Unreadable => e
    warn "osv_lockfile_diff: #{e.message}"
    exit 2
  end
end
