# frozen_string_literal: true

require "psych"

# Reads a GitHub Actions workflow on stdin and prints the Node major declared by
# its first actions/setup-node step. Exits 1 with the reason on stderr when none
# is declared in a form this can read. Stdlib only.
module OsvNodeMajor
  class Undeclared < StandardError; end

  module_function

  def major(source)
    workflow = Psych.safe_load(source)
    raise Undeclared, "workflow is not a mapping" unless workflow.is_a?(Hash) && workflow["jobs"].is_a?(Hash)

    step = first_setup_node(workflow["jobs"])
    raise Undeclared, "no actions/setup-node step" unless step

    with = step["with"]
    raise Undeclared, "setup-node step has no with block" unless with.is_a?(Hash)
    raise Undeclared, "setup-node uses node-version-file" if with.key?("node-version-file") && !with.key?("node-version")

    version = with["node-version"]
    raise Undeclared, "setup-node step has no node-version" if version.nil?

    match = /\A(\d+)(\.[0-9x*]+)*\z/.match(version.to_s)
    raise Undeclared, "unreadable node-version #{version.to_s.inspect}" unless match

    match[1]
  rescue Psych::Exception => e
    raise Undeclared, "malformed workflow YAML: #{e.message}"
  end

  def first_setup_node(jobs)
    jobs.each_value do |job|
      next unless job.is_a?(Hash) && job["steps"].is_a?(Array)

      job["steps"].each do |step|
        return step if step.is_a?(Hash) && step["uses"].to_s.start_with?("actions/setup-node@")
      end
    end
    nil
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    puts OsvNodeMajor.major($stdin.read)
  rescue OsvNodeMajor::Undeclared => e
    warn e.message
    exit 1
  end
end
