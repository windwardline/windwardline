# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/osv_node_major"

class OsvNodeMajorTest < Minitest::Test
  def wf(steps)
    "jobs:\n  a:\n    runs-on: x\n    steps:\n#{steps}\n"
  end

  def setup_node(with)
    "      - uses: actions/setup-node@0123456789abcdef0123456789abcdef01234567 # v6.0.0\n        with:\n#{with}"
  end

  def major(steps)
    OsvNodeMajor.major(wf(steps))
  end

  def test_accepted_spellings
    {"'24'" => "24", "24" => "24", "24.x" => "24", "24.1.0" => "24", "'22.12.0'" => "22", "24.1" => "24"}.each do |raw, want|
      assert_equal want, major(setup_node("          node-version: #{raw}")), raw
    end
  end

  def test_first_setup_node_wins
    steps = "#{setup_node("          node-version: 22")}\n#{setup_node("          node-version: 24")}"
    assert_equal "22", major(steps)
  end

  def test_other_actions_are_skipped
    steps = "      - uses: actions/checkout@abc\n#{setup_node("          node-version: 20")}"
    assert_equal "20", major(steps)
  end

  def test_errors
    assert_raises(OsvNodeMajor::Undeclared) { major(setup_node("          node-version-file: .nvmrc")) }
    assert_raises(OsvNodeMajor::Undeclared) { major("      - run: echo hi") }
    assert_raises(OsvNodeMajor::Undeclared) { major(setup_node("          cache: npm")) }
    assert_raises(OsvNodeMajor::Undeclared) { major(setup_node("          node-version: lts/*")) }
    assert_raises(OsvNodeMajor::Undeclared) { major(setup_node("          node-version: ${{ matrix.node }}")) }
    assert_raises(OsvNodeMajor::Undeclared) { OsvNodeMajor.major("jobs: [") }
    assert_raises(OsvNodeMajor::Undeclared) { OsvNodeMajor.major("just a string") }
  end
end
