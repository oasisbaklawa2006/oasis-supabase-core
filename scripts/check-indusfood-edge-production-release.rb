#!/usr/bin/env ruby
# Credential-free validation of both named Production release workflow contracts.
require "yaml"

def gate(condition, message)
  abort("INDUSFOOD EDGE RELEASE: #{message}") unless condition
end

{
  "submit-central-scan" => "40",
  "whatsapp-content-interpret" => "22",
}.each do |fn, version|
  path = ".github/workflows/#{fn}-production-release.yml"
  data = YAML.safe_load(File.read(path), aliases: false)
  trigger = data.fetch("on", data[true])
  gate(trigger.keys == ["workflow_dispatch"], "#{fn}: manual trigger required")
  inputs = trigger.fetch("workflow_dispatch").fetch("inputs")
  %w[deploy preview_uat_approved rollback_approved].each do |key|
    gate(inputs.fetch(key).fetch("default") == false, "#{fn}: unsafe default #{key}")
  end
  gate(data.fetch("permissions") == {"contents" => "read", "actions" => "read"}, "#{fn}: unexpected permissions")
  gate(data.fetch("concurrency").fetch("cancel-in-progress") == false, "#{fn}: unsafe cancellation")
  env = data.fetch("env")
  gate(env.fetch("PROJECT_REF") == "tcxvcatsqqertcnycuop", "#{fn}: wrong project")
  gate(env.fetch("FUNCTION_NAME") == fn && env.fetch("EXPECTED_LIVE_VERSION") == version, "#{fn}: wrong live baseline")
  jobs = data.fetch("jobs")
  gate(jobs.keys.sort == %w[contract deploy preflight], "#{fn}: unexpected jobs")
  gate(!jobs.fetch("contract").key?("environment"), "#{fn}: contract must be credential-free")
  gate(jobs.fetch("preflight").fetch("needs") == "contract", "#{fn}: missing contract prerequisite")
  gate(jobs.fetch("preflight").fetch("environment") == "supabase-production-readonly", "#{fn}: missing read-only environment")
  deploy = jobs.fetch("deploy")
  gate(deploy.fetch("needs") == "preflight" && deploy.fetch("environment") == "supabase-production", "#{fn}: missing protected deployment dependency")
  gate(deploy.fetch("if") == "github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && inputs.deploy == true && inputs.preview_uat_approved == true && inputs.rollback_approved == true", "#{fn}: unsafe deployment condition")
  jobs.each do |key, job|
    gate(!job["continue-on-error"], "#{fn}: nonfatal job")
    job.fetch("steps").each do |step|
      gate(!step["continue-on-error"], "#{fn}: nonfatal step")
      gate(!step.key?("if") || (key == "deploy" && step["name"] == "Archive sanitized deployment evidence" && step["if"] == "always()"), "#{fn}: conditional mandatory step")
    end
  end
  commands = jobs.values.flat_map { |job| job.fetch("steps").map { |step| step.fetch("run", "") } }.join("\n")
  deploy_commands = commands.lines.map(&:strip).grep(/\bsupabase\s+functions\s+deploy\b/)
  gate(deploy_commands == [%Q{supabase functions deploy #{fn} --project-ref "$PROJECT_REF" --use-api}], "#{fn}: exactly one named deploy required")
  gate(!commands.include?("--no-verify-jwt"), "#{fn}: gateway JWT bypass")
  gate(!commands.match?(/\bsupabase\s+secrets\s+(?:set|unset)/), "#{fn}: secret mutation")
  gate(commands.include?("production-migration-provenance.json") && commands.include?("20261212050100") && commands.include?("20261214074500"), "#{fn}: missing Phase A evidence")
  gate(commands.include?("approved") || commands.include?("APPROVED"), "#{fn}: missing reviewed evidence")
  gate(commands.include?("capture-live-edge-function-rollback-artifacts.sh") && commands.include?("edge-function-source-manifest.py"), "#{fn}: missing source and rollback proof")
  gate(commands.include?("live-after-download-safe.json") && commands.include?("verify_jwt == true"), "#{fn}: missing deployment readback")
  puts "#{fn}: protected named release contract passed"
end
