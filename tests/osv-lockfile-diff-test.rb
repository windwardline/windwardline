# frozen_string_literal: true

# Tests for scripts/osv_lockfile_diff.rb, driven through its CLI so the closing
# mutation runs the same way the real script does.

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "timeout"
require "tmpdir"

Encoding.default_external = Encoding::UTF_8

class OsvLockfileDiffTest < Minitest::Test
  SCRIPT = File.expand_path("../scripts/osv_lockfile_diff.rb", __dir__)
  GUARD = /^\s*offences << .*lockfileVersion.*\n/
  REGISTRY_CHECK = "url.is_a?(String) && url.start_with?(REGISTRY)"
  EVIL = "https://evil.example/cross-spawn-7.1.0.tgz"

  NPM_BEFORE = {
    "name" => "craft", "version" => "1.0.0", "lockfileVersion" => 3, "requires" => true,
    "packages" => {
      "" => {"name" => "craft", "version" => "1.0.0", "dependencies" => {"cross-spawn" => "^7.0.0", "ms" => "^2.1.0"}},
      "node_modules/cross-spawn" => {"version" => "7.0.6", "resolved" => "https://registry.npmjs.org/cross-spawn/-/cross-spawn-7.0.6.tgz", "integrity" => "sha512-a", "dependencies" => {"path-key" => "^3.1.0"}},
      "node_modules/path-key" => {"version" => "3.1.1", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.1.tgz", "integrity" => "sha512-b"},
      "node_modules/ms" => {"version" => "2.1.3", "resolved" => "https://registry.npmjs.org/ms/-/ms-2.1.3.tgz", "integrity" => "sha512-c"}
    }
  }.freeze

  PNPM_BEFORE = <<~YAML
    lockfileVersion: '9.0'

    settings:
      autoInstallPeers: true

    importers:
      .:
        dependencies:
          cross-spawn:
            specifier: ^7.0.0
            version: 7.0.6
          ms:
            specifier: ^2.1.0
            version: 2.1.3

    packages:
      cross-spawn@7.0.6:
        resolution: {integrity: sha512-a}
      path-key@3.1.1:
        resolution: {integrity: sha512-b}
      ms@2.1.3:
        resolution: {integrity: sha512-c}

    snapshots:
      cross-spawn@7.0.6:
        dependencies:
          path-key: 3.1.1
      path-key@3.1.1: {}
      ms@2.1.3: {}
  YAML

  def setup
    @dir = Dir.mktmpdir("osv-lockfile-diff")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def npm_after
    JSON.parse(JSON.generate(NPM_BEFORE)).tap do |lock|
      lock["packages"]["node_modules/cross-spawn"] =
        {"version" => "7.1.0", "resolved" => "https://registry.npmjs.org/cross-spawn/-/cross-spawn-7.1.0.tgz", "integrity" => "sha512-d", "dependencies" => {"path-key" => "^3.1.0", "which" => "^2.0.1"}}
      lock["packages"]["node_modules/which"] = {"version" => "2.0.2", "resolved" => "https://registry.npmjs.org/which/-/which-2.0.2.tgz", "integrity" => "sha512-e", "dependencies" => {"isexe" => "^2.0.0"}}
      lock["packages"]["node_modules/isexe"] = {"version" => "2.0.0", "resolved" => "https://registry.npmjs.org/isexe/-/isexe-2.0.0.tgz", "integrity" => "sha512-f"}
    end
  end

  def pnpm_after
    PNPM_BEFORE
      .sub("version: 7.0.6", "version: 7.1.0")
      .sub("  cross-spawn@7.0.6:\n    resolution: {integrity: sha512-a}",
           "  cross-spawn@7.1.0:\n    resolution: {integrity: sha512-d}\n  which@2.0.2:\n    resolution: {integrity: sha512-e}")
      .sub("  cross-spawn@7.0.6:\n    dependencies:\n      path-key: 3.1.1",
           "  cross-spawn@7.1.0:\n    dependencies:\n      path-key: 3.1.1\n      which: 2.0.2\n  which@2.0.2: {}")
  end

  # A transitive named package: path-key is reached only through cross-spawn,
  # so its bump also rewrites the edge in cross-spawn's snapshot. The shape of
  # pathfinder's minimatch run on 2026-12-05, refused through typescript-estree.
  def pnpm_transitive_after
    PNPM_BEFORE
      .sub("  path-key@3.1.1:\n    resolution: {integrity: sha512-b}",
           "  path-key@3.1.2:\n    resolution: {integrity: sha512-f}")
      .sub("      path-key: 3.1.1\n  path-key@3.1.1: {}",
           "      path-key: 3.1.2\n  path-key@3.1.2: {}")
  end

  def write(name, content)
    path = File.join(@dir, name)
    File.write(path, content.is_a?(String) ? content : "#{JSON.pretty_generate(content)}\n")
    path
  end

  # run KIND BEFORE AFTER ALLOW [SCRIPT] -> [stdout+stderr, exit status]
  def run_diff(kind, before, after, allow, script = SCRIPT)
    ext = kind == "npm" ? "json" : "yaml"
    out, status = Open3.capture2e("ruby", script, "--kind", kind,
                                  "--before", write("before.#{ext}", before),
                                  "--after", write("after.#{ext}", after), "--allow", allow)
    [out, status.exitstatus]
  end

  def assert_passes(result)
    assert_equal 0, result[1], result[0]
  end

  def assert_offends(result, *names)
    assert_equal 1, result[1], result[0]
    names.each { |n| assert_includes result[0], n }
  end

  def test_npm_named_package_bump_passes
    lock = JSON.parse(JSON.generate(NPM_BEFORE))
    lock["packages"]["node_modules/cross-spawn"]["version"] = "7.1.0"
    lock["packages"]["node_modules/cross-spawn"]["resolved"] = "https://registry.npmjs.org/cross-spawn/-/cross-spawn-7.1.0.tgz"
    assert_passes run_diff("npm", NPM_BEFORE, lock, "cross-spawn")
  end

  def test_npm_new_transitive_of_named_package_passes
    assert_passes run_diff("npm", NPM_BEFORE, npm_after, "cross-spawn")
  end

  def test_npm_unrelated_change_fails_naming_it
    lock = npm_after
    lock["packages"]["node_modules/ms"]["version"] = "2.1.4"
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/ms"
  end

  # A refresh inside an unchanged range passes when everything that loads the
  # refreshed package moved with the fix: it sits wholly inside the fix's own
  # subtree (thats-extra's @rolldown/pluginutils under rolldown, 2026-12-16;
  # owner-ruled the same day, reversing the earlier refusal).
  def npm_subtree_refresh
    npm_after.tap do |lock|
      lock["packages"]["node_modules/path-key"].merge!("version" => "3.1.2", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.2.tgz", "integrity" => "sha512-j")
    end
  end

  def test_npm_refresh_wholly_inside_the_fix_subtree_passes
    assert_passes run_diff("npm", NPM_BEFORE, npm_subtree_refresh, "cross-spawn")
  end

  # A refresh may move version, resolved and integrity only. One that gains an
  # install script runs code in CI and deploys, so a person reviews it.
  def test_npm_subtree_refresh_that_gains_an_install_script_fails
    lock = npm_subtree_refresh
    lock["packages"]["node_modules/path-key"]["hasInstallScript"] = true
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/path-key"
  end

  def test_npm_subtree_refresh_from_another_package_tarball_fails
    lock = npm_subtree_refresh
    lock["packages"]["node_modules/path-key"]["resolved"] = "https://registry.npmjs.org/evil/-/evil-3.1.2.tgz"
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/path-key"
  end

  # The 7-day --before cutoff can step a dependency back below a version locked
  # less than a week ago, where a fixed advisory can return; a person decides.
  def npm_subtree_downgrade
    before = JSON.parse(JSON.generate(NPM_BEFORE))
    before["packages"]["node_modules/path-key"].merge!("version" => "3.1.3", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.3.tgz")
    [before, npm_subtree_refresh]
  end

  def test_npm_subtree_downgrade_fails
    before, after = npm_subtree_downgrade
    assert_offends run_diff("npm", before, after, "cross-spawn"), "node_modules/path-key"
  end

  def test_npm_subtree_refresh_with_a_prerelease_fails_closed
    lock = npm_subtree_refresh
    lock["packages"]["node_modules/path-key"].merge!("version" => "3.1.2-beta.1", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.2-beta.1.tgz")
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/path-key"
  end

  def test_npm_subtree_refresh_with_the_registry_tarball_passes
    lock = npm_subtree_refresh
    lock["packages"]["node_modules/path-key"]["resolved"] = "https://registry.npmjs.org/path-key/-/path-key-3.1.2.tgz"
    lock["packages"]["node_modules/path-key"]["integrity"] = "sha512-j"
    assert_passes run_diff("npm", NPM_BEFORE, lock, "cross-spawn")
  end

  # ms also loads path-key and did not move, so the refresh reaches code the
  # fix never touched and still needs a person.
  def npm_shared_before
    JSON.parse(JSON.generate(NPM_BEFORE)).tap { |l| l["packages"]["node_modules/ms"]["dependencies"] = {"path-key" => "^3.1.0"} }
  end

  def test_npm_refresh_of_a_dependency_shared_outside_the_fix_fails
    lock = npm_subtree_refresh
    lock["packages"]["node_modules/ms"]["dependencies"] = {"path-key" => "^3.1.0"}
    assert_offends run_diff("npm", npm_shared_before, lock, "cross-spawn"), "node_modules/path-key"
  end

  def test_npm_refresh_the_root_loads_directly_fails
    before = JSON.parse(JSON.generate(NPM_BEFORE))
    before["packages"][""]["dependencies"]["path-key"] = "^3.1.0"
    lock = npm_subtree_refresh
    lock["packages"][""]["dependencies"]["path-key"] = "^3.1.0"
    assert_offends run_diff("npm", before, lock, "cross-spawn"), "node_modules/path-key"
  end

  # Mutation: if one moved dependent were enough, a shared dependency would
  # pass. Confirm the mutation landed before its result counts.
  SUBTREE_CHECK = "(loaders - allowed).empty?"
  def test_mutation_with_any_dependent_enough_passes_wrongly
    source = File.read(SCRIPT)
    assert_equal 1, source.scan(SUBTREE_CHECK).length, "subtree check not found exactly once"
    mutant = File.join(@dir, "mutant-subtree.rb")
    File.write(mutant, source.sub(SUBTREE_CHECK, "!(loaders & allowed).empty?"))
    assert_equal 0, File.read(mutant).scan(SUBTREE_CHECK).length, "mutation did not land"
    lock = npm_subtree_refresh
    lock["packages"]["node_modules/ms"]["dependencies"] = {"path-key" => "^3.1.0"}
    assert_passes run_diff("npm", npm_shared_before, lock, "cross-spawn", mutant)
  end

  # The named package's new version raised its range for an existing dependency,
  # so npm had to move it: vite 8.3.4 -> 8.4.2 took rolldown ~1.2.12 -> ~1.4.0,
  # and rolldown's exact pins took its bindings (craft, thats-extra, 2026-12-16).
  def npm_range_raised
    npm_after.tap do |lock|
      lock["packages"]["node_modules/cross-spawn"]["dependencies"]["path-key"] = "^3.1.2"
      lock["packages"]["node_modules/path-key"] =
        {"version" => "3.1.2", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.2.tgz", "integrity" => "sha512-g", "dependencies" => {"ms" => "2.1.4"}}
      lock["packages"]["node_modules/ms"] = {"version" => "2.1.4", "resolved" => "https://registry.npmjs.org/ms/-/ms-2.1.4.tgz", "integrity" => "sha512-h"}
    end
  end

  def test_npm_existing_dependency_whose_range_the_named_package_raised_passes
    assert_passes run_diff("npm", NPM_BEFORE, npm_range_raised, "cross-spawn")
  end

  def test_npm_range_raise_from_an_unnamed_parent_fails
    lock = JSON.parse(JSON.generate(NPM_BEFORE))
    lock["packages"]["node_modules/ms"] = {"version" => "2.1.4", "resolved" => "https://registry.npmjs.org/ms/-/ms-2.1.4.tgz", "integrity" => "sha512-h", "dependencies" => {"path-key" => "^3.1.2"}}
    lock["packages"]["node_modules/path-key"] = {"version" => "3.1.2", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.2.tgz", "integrity" => "sha512-g"}
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/ms", "node_modules/path-key"
  end

  # The raised edge resolves to the parent's own nested copy, so a same-named
  # copy elsewhere in the tree is not the one it loads and still offends.
  def test_npm_raised_range_admits_only_the_location_the_parent_loads
    lock = npm_range_raised
    lock["packages"]["node_modules/cross-spawn/node_modules/path-key"] = lock["packages"].delete("node_modules/path-key")
    before = JSON.parse(JSON.generate(NPM_BEFORE))
    before["packages"]["node_modules/other/node_modules/path-key"] = before["packages"]["node_modules/path-key"]
    lock["packages"]["node_modules/other/node_modules/path-key"] =
      {"version" => "3.1.3", "resolved" => "https://registry.npmjs.org/path-key/-/path-key-3.1.3.tgz", "integrity" => "sha512-i"}
    assert_offends run_diff("npm", before, lock, "cross-spawn"), "node_modules/other/node_modules/path-key"
  end

  # A parent installed under a workspace directory walks up past it to the
  # root node_modules, and the walk ends (it once looped at packages/web).
  def test_npm_raised_range_from_a_workspace_nested_parent_resolves_to_root
    before = JSON.parse(JSON.generate(NPM_BEFORE))
    before["packages"]["packages/web/node_modules/cross-spawn"] = before["packages"].delete("node_modules/cross-spawn")
    lock = npm_range_raised
    lock["packages"]["packages/web/node_modules/cross-spawn"] = lock["packages"].delete("node_modules/cross-spawn")
    result = Timeout.timeout(20) { run_diff("npm", before, lock, "cross-spawn") }
    assert_passes result
  end

  # A newly added parent has no earlier range, so it raised nothing.
  def test_npm_added_parent_does_not_admit_an_existing_entry
    lock = npm_after
    lock["packages"]["node_modules/which"]["dependencies"]["ms"] = "^2.1.4"
    lock["packages"]["node_modules/ms"] = {"version" => "2.1.4", "resolved" => "https://registry.npmjs.org/ms/-/ms-2.1.4.tgz", "integrity" => "sha512-h"}
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/ms"
  end

  # Mutation: if any edge of an admitted parent admitted its target, a package
  # the named one merely still depends on could move freely (the path-key case
  # above). Confirm the mutation landed before its result counts.
  RANGE_CHECK = "was_deps[name] != deps[name]"
  def test_mutation_without_range_check_passes_wrongly
    source = File.read(SCRIPT)
    assert_equal 1, source.scan(RANGE_CHECK).length, "range check not found exactly once"
    mutant = File.join(@dir, "mutant-range.rb")
    File.write(mutant, source.sub(RANGE_CHECK, "true"))
    assert_equal 0, File.read(mutant).scan(RANGE_CHECK).length, "mutation did not land"
    lock = npm_after
    lock["packages"]["node_modules/path-key"]["version"] = "3.1.2"
    assert_passes run_diff("npm", NPM_BEFORE, lock, "cross-spawn", mutant)
  end

  def test_npm_added_package_nobody_named_fails
    lock = JSON.parse(JSON.generate(NPM_BEFORE))
    lock["packages"]["node_modules/left-pad"] = {"version" => "1.3.0"}
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/left-pad"
  end

  def test_npm_root_entry_change_fails
    lock = JSON.parse(JSON.generate(NPM_BEFORE))
    lock["packages"][""]["dependencies"]["left-pad"] = "^1.3.0"
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "<root>"
  end

  def test_npm_lockfile_version_change_fails
    lock = JSON.parse(JSON.generate(NPM_BEFORE)).merge("lockfileVersion" => 2)
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "lockfileVersion"
  end

  def test_pnpm_named_bump_with_new_transitive_passes
    assert_passes run_diff("pnpm", PNPM_BEFORE, pnpm_after, "cross-spawn")
  end

  def test_pnpm_transitive_bump_rewriting_its_parent_edge_passes
    assert_passes run_diff("pnpm", PNPM_BEFORE, pnpm_transitive_after, "path-key")
  end

  def test_pnpm_parent_edge_to_an_unnamed_package_fails
    after = pnpm_transitive_after.sub("      path-key: 3.1.2\n", "      path-key: 3.1.2\n      ms: 2.1.3\n")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "path-key"), "snapshots/cross-spawn@7.0.6"
  end

  def test_pnpm_parent_change_outside_its_edges_fails
    after = pnpm_transitive_after.sub("  cross-spawn@7.0.6:\n    dependencies:", "  cross-spawn@7.0.6:\n    optional: true\n    dependencies:")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "path-key"), "snapshots/cross-spawn@7.0.6"
  end

  def test_pnpm_unrelated_packages_and_snapshots_changes_fail
    after = pnpm_after.sub("ms@2.1.3:\n    resolution: {integrity: sha512-c}", "ms@2.1.4:\n    resolution: {integrity: sha512-g}")
                      .sub("  ms@2.1.3: {}", "  ms@2.1.4: {}")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "cross-spawn"), "packages/ms@2.1.4", "snapshots/ms@2.1.4"
  end

  def test_pnpm_unrelated_importer_change_fails
    after = pnpm_after.sub("version: 2.1.3", "version: 2.1.4")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "cross-spawn"), "importers/./dependencies/ms"
  end

  def test_pnpm_settings_change_fails
    after = pnpm_after.sub("autoInstallPeers: true", "autoInstallPeers: false")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "cross-spawn"), "settings"
  end

  def test_pnpm_lockfile_version_change_fails
    assert_offends run_diff("pnpm", PNPM_BEFORE, pnpm_after.sub("'9.0'", "'6.0'"), "cross-spawn"), "lockfileVersion"
  end

  def npm_from(url)
    npm_after.tap { |l| l["packages"]["node_modules/cross-spawn"]["resolved"] = url }
  end

  def test_npm_entry_from_another_host_fails
    assert_offends run_diff("npm", NPM_BEFORE, npm_from(EVIL), "cross-spawn"), "node_modules/cross-spawn: not resolved from"
  end

  def test_npm_entry_without_resolved_fails
    lock = npm_after
    lock["packages"]["node_modules/which"].delete("resolved")
    assert_offends run_diff("npm", NPM_BEFORE, lock, "cross-spawn"), "node_modules/which: not resolved from"
  end

  def test_npm_registry_lookalike_host_fails
    assert_offends run_diff("npm", NPM_BEFORE, npm_from("https://registry.npmjs.org.evil.example/x.tgz"), "cross-spawn"),
                   "not resolved from"
  end

  def test_pnpm_tarball_from_another_host_fails
    after = pnpm_after.sub("resolution: {integrity: sha512-d}", "resolution: {integrity: sha512-d, tarball: '#{EVIL}'}")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "cross-spawn"), "packages/cross-spawn@7.1.0: not resolved from"
  end

  def test_pnpm_registry_tarball_passes
    after = pnpm_after.sub("resolution: {integrity: sha512-d}",
                           "resolution: {integrity: sha512-d, tarball: 'https://registry.npmjs.org/cross-spawn/-/cross-spawn-7.1.0.tgz'}")
    assert_passes run_diff("pnpm", PNPM_BEFORE, after, "cross-spawn")
  end

  def test_pnpm_git_resolution_fails
    after = pnpm_after.sub("resolution: {integrity: sha512-d}", "resolution: {type: git, repo: 'https://evil.example/x.git', commit: abc}")
    assert_offends run_diff("pnpm", PNPM_BEFORE, after, "cross-spawn"), "packages/cross-spawn@7.1.0: not resolved from"
  end

  # Mutation: without the registry check, a tarball from another host passes.
  # Confirm the mutation landed before its result counts.
  def test_mutation_without_registry_check_passes_wrongly
    source = File.read(SCRIPT)
    assert_equal 1, source.scan(REGISTRY_CHECK).length, "registry check not found exactly once"
    mutant = File.join(@dir, "mutant-registry.rb")
    File.write(mutant, source.sub(REGISTRY_CHECK, "true"))
    assert_equal 0, File.read(mutant).scan(REGISTRY_CHECK).length, "mutation did not land"
    assert_passes run_diff("npm", NPM_BEFORE, npm_from(EVIL), "cross-spawn", mutant)
  end

  # Mutation: if any changed edge passed, a parent could pick up an edge to a
  # package nobody named. Confirm the mutation landed before its result counts.
  EDGE_CHECK = "b[dep] == a[dep] || allow.include?(dep)"
  def test_mutation_without_edge_name_check_passes_wrongly
    source = File.read(SCRIPT)
    assert_equal 1, source.scan(EDGE_CHECK).length, "edge check not found exactly once"
    mutant = File.join(@dir, "mutant-edge.rb")
    File.write(mutant, source.sub(EDGE_CHECK, "true"))
    assert_equal 0, File.read(mutant).scan(EDGE_CHECK).length, "mutation did not land"
    after = pnpm_transitive_after.sub("      path-key: 3.1.2\n", "      path-key: 3.1.2\n      ms: 2.1.3\n")
    assert_passes run_diff("pnpm", PNPM_BEFORE, after, "path-key", mutant)
  end

  def test_unreadable_input_is_usage_error_not_pass
    out, status = Open3.capture2e("ruby", SCRIPT, "--kind", "npm", "--before", write("b.json", "{"),
                                  "--after", write("a.json", NPM_BEFORE), "--allow", "x")
    assert_equal 2, status.exitstatus, out
    out, status = Open3.capture2e("ruby", SCRIPT, "--kind", "yarn", "--before", "x", "--after", "y", "--allow", "x")
    assert_equal 2, status.exitstatus, out
  end

  # Mutation: without the lockfileVersion comparison, a 3 -> 2 rewrite would
  # pass. Confirm the mutation landed before its result counts.
  def test_mutation_without_lockfile_version_guard_passes_wrongly
    source = File.read(SCRIPT)
    assert_equal 1, source.scan(GUARD).length, "guard line not found exactly once"
    mutant = File.join(@dir, "mutant.rb")
    File.write(mutant, source.sub(GUARD, ""))
    assert_equal 0, File.read(mutant).scan(/lockfileVersion.*!=|!=.*lockfileVersion/).length, "mutation did not land"
    lock = JSON.parse(JSON.generate(NPM_BEFORE)).merge("lockfileVersion" => 2)
    assert_passes run_diff("npm", NPM_BEFORE, lock, "cross-spawn", mutant)
  end
end
