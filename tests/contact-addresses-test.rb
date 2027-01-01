# frozen_string_literal: true

# Tests for scripts/contact_addresses.rb (FLEET.md "Contact addresses").
#
# APPROVED below is the owner's table, held here on purpose. The script's map and
# FLEET.md's table must both equal it, so neither can change alone. Only the owner
# changes it, by a pull request that says so.

require "digest"
require "json"
require "minitest/autorun"
require "open3"
require "tmpdir"

Encoding.default_external = Encoding::UTF_8

require_relative "../scripts/contact_addresses"

class ContactAddressesTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "scripts/contact_addresses.rb")
  D = "windwardline.com"

  APPROVED = {
    "help" => "every product and app",
    "hello" => "windwardline-com",
    "labs" => "windwardline-labs",
    "media" => "windwardline-media",
    "strategy" => "windwardline-strategy",
    "mlp" => "portfolio windwardline",
    "login" => "sign-in sender, never shown",
    "support" => "never public"
  }.freeze

  # FLEET.md's table and the two sentences under it, word for word.
  APPROVED_TEXT = <<~MD
    | Address | Use | Repositories |
    |---|---|---|
    | `help@windwardline.com` | Contact, and the Reply-To on every app email where the mail service allows one. The subject names the app: `[Pathfinder] Help` | every product and app |
    | `hello@windwardline.com` | Contact on windwardline.com | `windwardline-com` |
    | `labs@windwardline.com` | Contact on the Labs site | `windwardline-labs` |
    | `media@windwardline.com` | Contact on the Media site | `windwardline-media` |
    | `strategy@windwardline.com` | Contact on the Strategy site | `windwardline-strategy` |
    | `mlp@windwardline.com` | Contact on michaelpeacock.dev and the GitHub profile README | `portfolio` `windwardline` |
    | `login@windwardline.com` | Sends sign-in email | sign-in sender, never shown |
    | `support@windwardline.com` | None | never public |

    Every public product gives a visible way to make contact. No personal email
    address appears on any public surface.
  MD

  APP = "export const M = 'mailto:help@#{D}?subject=%5BFixture%5D%20Help';\n"
  LIVE = "- This repository and the deployment at https://fixture.#{D}\n"

  def findings(repo, files)
    ContactAddresses.findings(repo, files)
  end

  def assert_flags(pattern, repo, files)
    found = findings(repo, files).map(&:last)
    assert found.any? { |f| f.match?(pattern) }, "expected #{pattern.inspect} in #{found.inspect}"
  end

  # --- the approved table ----------------------------------------------------

  def test_the_scripts_map_is_the_approved_table
    by_local = ContactAddresses::CONTACT.group_by(&:last).transform_values { |rows| rows.map(&:first).sort.join(" ") }
    expected = APPROVED.select { |local, _| %w[hello labs media strategy mlp].include?(local) }
    assert_equal expected, by_local, "only the owner changes the contact rule"
    assert_equal "help", ContactAddresses::DEFAULT_CONTACT
    assert_equal "login", ContactAddresses::SENDER
    assert_equal %w[ops], ContactAddresses::UNPUBLISHED
  end

  def test_fleet_md_carries_the_approved_table
    section = File.read(File.join(ROOT, "FLEET.md"))[/^## Contact addresses.*?(?=^## )/m]
    refute_nil section, "FLEET.md has no Contact addresses section"
    assert_equal APPROVED_TEXT, section[/^\| Address.*?(?=\n\*\*Enforcement)/m], "only the owner changes the contact rule"
    rows = APPROVED_TEXT.scan(/^\| `([a-z]+)@windwardline\.com` \| [^|]+ \| ([^|]+) \|$/)
                        .to_h { |local, repos| [local, repos.delete("`").strip] }
    assert_equal APPROVED, rows
    assert_match(/owner-ruled 2026-12-31/, section)
    assert_match(%r{scripts/contact_addresses\.rb}, section)
  end

  def test_the_checkers_holds_match_the_held_repos_register
    register = File.read(File.join(ROOT, "FLEET.md"))[/^## Held repos.*?(?=^## )/m]
    rows = register.scan(/^\| `([^`]+)` \|[^\n]*contact addresses/).flatten.sort
    held = File.read(File.join(ROOT, "scripts/fleet-conformance.sh"))[/^CONTACT_HELD="([^"]*)"/, 1]
    refute_nil held, "the checker declares no CONTACT_HELD"
    assert_equal rows, held.split.sort
  end

  # --- wrong addresses -------------------------------------------------------

  def test_every_approved_address_passes_only_in_its_own_repositories
    homes = { "help" => "fixture", "hello" => "windwardline-com", "labs" => "windwardline-labs",
              "media" => "windwardline-media", "strategy" => "windwardline-strategy", "mlp" => "portfolio" }
    homes.each do |local, home|
      homes.each_value do |repo|
        found = findings(repo, "src/a.ts" => "const a = '#{local}@#{D}';\n")
        repo == home ? assert_empty(found) : refute_empty(found, "#{local}@ passed in #{repo}")
      end
    end
  end

  def test_an_unknown_repository_is_held_to_help
    assert_empty findings("made-tomorrow", "index.html" => "help@#{D}")
    assert_flags(/index\.html:2: hello@/, "made-tomorrow", "index.html" => "\nhello@#{D}")
  end

  def test_support_and_unlisted_addresses_fail_everywhere
    %w[fixture portfolio windwardline-com].each do |repo|
      %w[support info SUPPORT help+x].each do |local|
        refute_empty findings(repo, "README.md" => "Write to #{local}@#{D}."), local
      end
    end
  end

  def test_a_subdomain_address_fails
    refute_empty findings("fixture", "index.html" => "help@mail.#{D}")
  end

  def test_encoded_addresses_are_read
    ["support%40#{D}", "support&#64;#{D}", "support&#x40;#{D}", "support&commat;#{D}", "support\\u0040#{D}"].each do |text|
      assert_flags(/support@/, "fixture", "a.html" => text)
    end
  end

  def test_an_address_assembled_from_pieces_fails
    assert_flags(/assembled/, "fixture", "src/a.ts" => "const a = `${box}@#{D}`;")
    assert_flags(/assembled/, "fixture", "src/a.ts" => "const a = box + '@#{D}';")
  end

  def test_a_role_joined_to_a_computed_host_fails
    ["`support@${D}`", "'support@' + host", "\"hello@\\(host)\""].each do |text|
      assert_flags(/assembled/, "fixture", "src/a.ts" => text)
    end
    assert_empty findings("fixture", "scripts/a.mjs" => "`login@${host}`")
    assert_flags(/assembled/, "fixture", "src/a.tsx" => "`login@${host}`")
    assert_empty findings("fixture", "a.sh" => "npm i core@${V}; postgres://u:p@${HOST}/db")
  end

  def test_an_address_after_an_escape_is_read_whole
    ["'Questions?\\nhelp@#{D}'", "'\\thelp@#{D}'", "body=a%20help@#{D}", "\\u003chelp@#{D}"].each do |text|
      assert_empty findings("fixture", "src/a.ts" => text), text
    end
  end

  def test_copied_recipients_are_checked
    %w[cc bcc].each do |field|
      assert_flags(/boss@elsewhere\.org/, "fixture", "a.html" => "mailto:help@#{D}?#{field}=boss@elsewhere.org&subject=[F] Help")
    end
  end

  def test_personal_mailboxes_fail
    %w[yahoo.co.uk outlook.fr mail.com zoho.com gmail.com icloud.com me.com outlook.com proton.me].each do |host|
      assert_flags(/personal/, "portfolio", "index.html" => "someone@#{host}")
    end
  end

  def test_a_mailto_to_any_other_address_fails
    assert_flags(/someone@elsewhere\.org/, "fixture", "a.html" => "<a href=\"mailto:someone@elsewhere.org\">")
    assert_empty findings("fixture", "a.html" => "<a href=\"mailto:?subject=Shared\">")
  end

  def test_placeholders_and_package_versions_are_not_contacts
    text = "you@example.com name@company.com brace@5.0.12.patch icon@2x.png @windwardline/core"
    assert_empty findings("fixture", "src/a.tsx" => text)
  end

  # --- the sender ------------------------------------------------------------

  def test_login_is_a_sender_and_never_a_contact
    assert_empty findings("fixture", "src/mail.ts" => "const FROM = 'Fixture <login@#{D}>';")
    assert_flags(/login@.*shown/, "fixture", "index.html" => "login@#{D}")
    assert_flags(/login@.*shown/, "fixture", "src/a.tsx" => "<p>login@#{D}</p>")
    assert_flags(/login@.*shown/, "fixture", "README.md" => "login@#{D}")
    assert_flags(/login@.*shown/, "fixture", "V.swift" => "Text(\"login@#{D}\")")
    assert_flags(/login@.*shown/, "fixture", "messages/en.json" => "{\"a\":\"login@#{D}\"}")
    assert_flags(/login@.*shown/, "fixture", "src/a.ts" => "'mailto:login@#{D}'")
  end

  def test_a_resend_call_without_reply_to_fails
    send = "fetch('https://api.resend.com/emails', { body })"
    assert_flags(/reply/i, "fixture", "src/mail.ts" => send)
    assert_empty findings("fixture", "src/mail.ts" => "#{send}; reply_to: x")
  end

  # --- the subject -----------------------------------------------------------

  def test_help_mail_names_the_app_in_its_subject
    assert_empty findings("fixture", "src/a.ts" => APP)
    assert_flags(/subject/, "fixture", "a.html" => "\"mailto:help@#{D}\"")
    assert_flags(/subject/, "fixture", "a.html" => "\"mailto:help@#{D}?subject=Help\"")
    assert_flags(/subject/, "fixture", "a.html" => "\"mailto:help@#{D}?subject=\"")
    assert_empty findings("fixture", "src/a.ts" => "`mailto:help@#{D}?subject=${encodeURIComponent(s)}`")
    assert_empty findings("fixture", "a.swift" => "\"mailto:help@#{D}?subject=\\(subject)\"")
    assert_empty findings("fixture", "a.html" => "mailto:help@#{D}?subject=&#91;Fixture&#93;%20Help")
    assert_empty findings("fixture", "src/a.ts" => "'mailto:help@#{D}' + '?subject=' + s")
    assert_empty findings("fixture", "src/a.ts" => "`mailto:help@#{D}?${params}`")
    assert_empty findings("fixture", "src/a.ts" => "/^mailto:[^@]+@.+$/")
    assert_flags(/needs a subject/, "fixture", "README.md" => "Use mailto:help@#{D}.")
    assert_empty findings("fixture", "src/a.ts" => "'mailto:help@#{D}?subject=' + s")
  end

  # --- a visible way to make contact -----------------------------------------

  def test_a_live_product_without_a_contact_fails
    assert_flags(/no visible contact/, "fixture", "SECURITY.md" => LIVE, "src/a.tsx" => "hi")
    assert_empty findings("fixture", "SECURITY.md" => LIVE, "src/a.ts" => APP)
  end

  def test_a_contact_only_in_a_readme_a_script_or_a_comment_is_not_visible
    ["README.md", "scripts/a.mjs", ".github/a.js"].each do |path|
      assert_flags(/no visible contact/, "fixture", "SECURITY.md" => LIVE, path => APP)
    end
    assert_flags(/no visible contact/, "fixture", "SECURITY.md" => LIVE, "a.html" => "<!-- #{APP} -->")
    assert_flags(/no visible contact/, "fixture", "SECURITY.md" => LIVE, "src/a.ts" => "// #{APP}")
  end

  def test_a_block_comment_a_mail_function_or_a_reply_to_is_not_visible
    [{ "src/a.tsx" => "{/* #{APP} */}" }, { "src/a.ts" => "/*\n  #{APP}\n*/" }, { "supabase/functions/send/index.ts" => APP },
     { "src/mail.ts" => "replyTo: 'help@#{D}'", "src/share.tsx" => "'mailto:?subject=hi'" }].each do |files|
      assert_flags(/no visible contact/, "fixture", { "SECURITY.md" => LIVE }.merge(files))
    end
  end

  def test_a_link_built_from_a_constant_is_visible
    files = { "src/c.ts" => "export const E = 'help@#{D}'", "src/f.tsx" => "`mailto:${E}?subject=${s}`" }
    assert_empty findings("fixture", files.merge("SECURITY.md" => LIVE))
  end

  def test_a_repository_with_no_production_origin_needs_no_contact
    assert_empty findings("fixture", "SECURITY.md" => "See https://github.com/x/y, https://docs.github.com/z and https://{{DOMAIN}}")
  end

  # --- what is read ----------------------------------------------------------

  def test_history_tests_contracts_and_binaries_are_not_read
    %w[docs/a.md LICENSE AGENTS.md CLAUDE.md package-lock.json pnpm-lock.yaml tests/a.ts apps/web/tests/a.ts
       src/a.test.ts e2e/a.spec.ts scripts/a-test.sh scripts/test_a.py Engine/Tests/KitTests/A.swift a.png a.woff2].each do |path|
      refute ContactAddresses.read?("fixture", path), path
    end
  end

  def test_user_facing_source_is_read
    %w[README.md SECURITY.md index.html src/app/page.tsx src/app/docs/page.tsx public/og.svg src/contest.ts src/app/contests/page.tsx app/blood-test.html src/eye-test.tsx public/test_drive.html
       supabase/templates/link.html scripts/ops/brand.sh .github/ISSUE_TEMPLATE/config.yml messages/en.json].each do |path|
      assert ContactAddresses.read?("fixture", path), path
    end
  end

  def test_the_rules_own_files_are_skipped_only_in_their_own_repository
    %w[FLEET.md scripts/contact_addresses.rb].each do |path|
      refute ContactAddresses.read?("windwardline", path)
      assert ContactAddresses.read?("fixture", path)
    end
  end

  # --- audit through a stub gh -----------------------------------------------

  def blob_sha(data)
    # nosemgrep: ruby.lang.security.weak-hashes-sha1.weak-hashes-sha1 -- git names blobs by SHA-1; the fixture must hash the way git does.
    Digest::SHA1.hexdigest("blob #{data.bytesize}\0".b + data.b)
  end

  def audit(files, repo: "fixture", held: "", truncated: false, corrupt: false, refuse: false)
    Dir.mktmpdir do |dir|
      tree = files.map { |path, data| { "type" => "blob", "path" => path, "sha" => blob_sha(data) } }
      File.write(File.join(dir, "tree.json"), JSON.generate("tree" => tree, "truncated" => truncated))
      files.each_value { |data| File.write(File.join(dir, blob_sha(data)), corrupt ? "other" : data) }
      gh = File.join(dir, "gh")
      File.write(gh, <<~SH)
        #!/bin/bash
        endpoint="${@: -1}"
        #{refuse ? 'printf "HTTP/2.0 403 Forbidden\\r\\n\\r\\n{}"; exit 1' : ""}
        printf 'HTTP/2.0 200 OK\\r\\n\\r\\n'
        case "$endpoint" in
          */git/trees/*) cat "#{dir}/tree.json" ;;
          */git/blobs/*) cat "#{dir}/${endpoint##*/}" ;;
          *) exit 97 ;;
        esac
      SH
      File.chmod(0o755, gh)
      env = { "PATH" => "#{dir}:#{ENV.fetch("PATH")}", "FLEET_RETRY_DELAYS" => "0" }
      out, err, status = Open3.capture3(env, "ruby", SCRIPT, "audit", "--snapshot-manifest", "-", "1", held,
                                        stdin_data: "#{repo}\t#{"a" * 40}\n")
      return [status.exitstatus, out + err]
    end
  end

  GOOD = { "SECURITY.md" => LIVE, "index.html" => APP }.freeze

  def test_audit_passes_a_conformant_repository_and_says_what_it_read
    code, text = audit(GOOD)
    assert_equal 0, code, text
    assert_match(/Contact addresses conformant — 2 file\(s\) across 1 repo\(s\)/, text)
  end

  def test_one_wrong_address_turns_the_same_repository_red
    code, text = audit(GOOD.merge("index.html" => "#{APP}support@#{D}"))
    assert_equal 1, code, text
    assert_match(/fixture +index\.html:2: support@/, text)
  end

  def test_an_audit_that_examined_nothing_is_incomplete
    [{}, { "docs/a.md" => "x", "LICENSE" => "y" }].each do |files|
      code, text = audit(files)
      assert_equal 2, code, text
      assert_match(/CONTACT ADDRESS AUDIT INCOMPLETE.*nothing/, text)
    end
  end

  def test_ops_alone_is_incomplete_because_it_is_not_read
    code, text = audit(GOOD, repo: "ops")
    assert_equal 2, code, text
    assert_match(/nothing/, text)
  end

  def test_reads_that_did_not_complete_are_incomplete
    [{ truncated: true }, { corrupt: true }, { refuse: true }].each do |fault|
      code, text = audit(GOOD, **fault)
      assert_equal 2, code, "#{fault} #{text}"
      assert_match(/CONTACT ADDRESS AUDIT INCOMPLETE/, text)
    end
  end

  def test_a_hold_excuses_a_missing_contact_and_says_so
    code, text = audit({ "SECURITY.md" => LIVE, "index.html" => "hi" }, held: "fixture")
    assert_equal 0, code, text
    assert_match(/fixture +.*no visible contact.*held/, text)
    refute_match(/addresses conformant/, text)
  end

  def test_a_hold_never_excuses_a_wrong_address
    code, text = audit({ "SECURITY.md" => LIVE, "index.html" => "support@#{D}" }, held: "fixture")
    assert_equal 1, code, text
  end

  def test_a_hold_outlived_by_its_gap_fails
    code, text = audit(GOOD, held: "fixture")
    assert_equal 1, code, text
    assert_match(/hold-premise-stale/, text)
  end

  def test_a_hold_on_an_unknown_repository_is_incomplete
    code, text = audit(GOOD, held: "gone")
    assert_equal 2, code, text
    assert_match(/gone/, text)
  end

  def test_a_crash_is_incomplete_and_never_drift
    _out, err, status = Open3.capture3("ruby", SCRIPT, "audit", "--snapshot-manifest", "/nonexistent", "1")
    assert_equal 2, status.exitstatus
    assert_match(/CONTACT ADDRESS AUDIT INCOMPLETE/, err)
  end

  def test_bad_usage_is_incomplete
    _out, err, status = Open3.capture3("ruby", SCRIPT, "audit")
    assert_equal 2, status.exitstatus
    assert_match(/usage/, err)
  end
end
