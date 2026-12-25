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
    steps = Psych.safe_load(source).dig("jobs", "gate", "steps")
    runs = steps.map { |s| s["run"] }.compact
    assert_equal 1, runs.length, "gate job must have exactly one run step"
    runs.first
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
