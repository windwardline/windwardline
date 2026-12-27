# frozen_string_literal: true

# Runs the gate step of .github/workflows/claude-review.yml, the fleet
# reusable, exactly as written in the workflow, so what is tested is what ships.

require "minitest/autorun"
require "open3"
require "psych"
require "tmpdir"

Encoding.default_external = Encoding::UTF_8

class ClaudeReviewGateTest < Minitest::Test
  WORKFLOW = File.expand_path("../.github/workflows/claude-review.yml", __dir__)

  def gate_script(source = File.read(WORKFLOW))
    step_script("k", source)
  end

  def step_script(id, source = File.read(WORKFLOW))
    steps = Psych.safe_load(source).dig("jobs", "gate", "steps")
    assert_equal %w[k spec], steps.map { |s| s["id"] }, "gate job must have exactly these steps"
    steps.find { |s| s["id"] == id }["run"]
  end

  # Runs the spec step with a gh that answers from the arguments given.
  def spec(title:, body:, files:, broken: false)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "title"), title)
      File.write(File.join(dir, "body"), body)
      File.write(File.join(dir, "files"), files)
      File.write(File.join(dir, "gh"), <<~SH, perm: 0o755)
        #!/bin/sh
        #{broken ? "exit 1" : ""}
        case "$*" in
          *files*) cat "#{dir}/files" ;;
          *.title) cat "#{dir}/title" ;;
          *) cat "#{dir}/body" ;;
        esac
      SH
      out = File.join(dir, "output")
      File.write(out, "")
      env = {"PATH" => "#{dir}:#{ENV.fetch("PATH")}", "PULL" => "repos/x/y/pulls/1", "GITHUB_OUTPUT" => out}
      log, status = Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", step_script("spec"))
      assert status.success?, log
      File.read(out)[/^spec=(.*)$/, 1]
    end
  end

  BIG = "300 src/a.ts\n101 src/b.ts\n"

  def test_a_large_change_without_a_spec_is_missing_one
    ["", "Adds a thing.", "Spec: none", "Spec: none.", "The spec: docs/x.md is old", "Spec:"].each do |body|
      assert_equal "missing", spec(title: "feat(ui): add a thing", body: body, files: BIG), body.inspect
    end
  end

  def test_a_spec_or_a_reason_is_accepted
    ["Intro.\r\n\r\nSpec: docs/specs/thing.md\r\nMore.", "Spec: https://example.com/doc",
     "spec: none, a mechanical move of one module"].each do |body|
      assert_equal "cited", spec(title: "feat!: add a thing", body: body, files: BIG), body.inspect
    end
  end

  def test_the_title_does_not_matter
    ["fix: large", "chore(x): move", "docs: rewrite", "no type at all"].each do |title|
      assert_equal "missing", spec(title: title, body: "", files: BIG), title
    end
  end

  def test_only_large_changes_need_one
    assert_equal "not-needed", spec(title: "feat: small", body: "", files: "400 a.ts\n")
    assert_equal "not-needed", spec(title: "feat: deps", body: "", files: "9000 package-lock.json\n9000 web/pnpm-lock.yaml\n5 a.ts\n")
  end

  def test_an_unreadable_pull_request_is_unknown_not_fine
    assert_equal "unknown", spec(title: "feat: x", body: "", files: BIG, broken: true)
  end

  def test_the_review_is_told_the_measured_status
    prompt = Psych.safe_load(File.read(WORKFLOW)).dig("jobs", "review", "steps").last.dig("with", "prompt")
    assert_includes prompt, "${{ needs.gate.outputs.spec }}"
  end

  # gate(OAUTH, AUTHOR_TYPE) -> {"review" => ..., "cred" => ...}
  def gate(oauth:, author_type:, script: gate_script)
    Dir.mktmpdir do |dir|
      out = File.join(dir, "output")
      File.write(out, "")
      env = {"OAUTH" => oauth, "AUTHOR_TYPE" => author_type, "AUTHOR" => "someone", "GITHUB_OUTPUT" => out}
      log, status = Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", script)
      assert status.success?, log
      File.readlines(out, chomp: true).to_h { |l| l.split("=", 2) }
    end
  end

  def test_human_pr_with_credential_is_reviewed
    assert_equal "yes", gate(oauth: "tok", author_type: "User")["review"]
  end

  # claude-code-action refuses every non-human actor not on allowed_bots, so a
  # bot PR (the OSV sweeper's windward-line-automerge[bot], Dependabot) is
  # skipped here rather than failed there (craft#98 and #99, 2026-12-16).
  def test_bot_pr_is_skipped_not_failed
    assert_equal "no", gate(oauth: "tok", author_type: "Bot")["review"]
  end

  def test_missing_credential_is_skipped
    result = gate(oauth: "", author_type: "User")
    assert_equal "no", result["review"]
    assert_equal "none", result["cred"]
  end

  # An unknown or empty author type is not proof of a human: fail closed to a
  # skip with a reason, never a red check.
  def test_unknown_author_type_is_skipped
    assert_equal "no", gate(oauth: "tok", author_type: "")["review"]
  end

  def test_review_job_runs_only_on_gate_yes
    cond = Psych.safe_load(File.read(WORKFLOW)).dig("jobs", "review", "if")
    assert_equal "needs.gate.outputs.review == 'yes'", cond
  end

  CALLERS = %w[templates/claude-review.yml .github/workflows/claude-review-caller.yml].map do |path|
    File.expand_path("../#{path}", __dir__)
  end

  # A required check that is skipped counts as a pass, and one that never
  # reports blocks for good, so this job must run whatever the review did.
  def test_review_finished_always_reports_after_the_review
    CALLERS.each do |path|
      job = Psych.safe_load(File.read(path)).dig("jobs", "review-finished")
      assert_equal "Review finished", job["name"], path
      assert_equal "review", job["needs"], path
      assert_equal "${{ always() }}", job["if"], path
      assert_equal({}, job["permissions"], path)
    end
  end

  def test_review_finished_passes_however_the_review_ended_and_says_so
    CALLERS.each do |path|
      script = Psych.safe_load(File.read(path)).dig("jobs", "review-finished", "steps", 0, "run")
      %w[success skipped failure cancelled].each do |result|
        Dir.mktmpdir do |dir|
          env = {"RESULT" => result, "GITHUB_STEP_SUMMARY" => File.join(dir, "summary")}
          log, status = Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", script)
          assert status.success?, "#{result}: #{log}"
          assert_equal %w[failure cancelled].include?(result), log.include?("::warning::"), result
          assert_includes File.read(env["GITHUB_STEP_SUMMARY"]), result
        end
      end
    end
  end

  # Mutation: without the author check a bot PR would reach the action and fail.
  BOT_CHECK = '[ "$AUTHOR_TYPE" = "User" ]'
  def test_mutation_without_author_check_reviews_bots
    source = File.read(WORKFLOW)
    assert_equal 1, source.scan(BOT_CHECK).length, "author check not found exactly once"
    mutant = source.sub(BOT_CHECK, "true")
    assert_equal 0, mutant.scan(BOT_CHECK).length, "mutation did not land"
    assert_equal "yes", gate(oauth: "tok", author_type: "Bot", script: gate_script(mutant))["review"]
  end
end
