#!/usr/bin/env ruby
require "yaml"

def check(ok, message)
  raise ArgumentError, message unless ok
end

def workflow(path)
  YAML.safe_load(File.read(".github/workflows/#{path}-production-release.yml"), aliases: false)
end

def active(step)
  step.fetch("run", "").lines.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
end

def wa_postcutover?(name)
  %w[whatsapp-content-interpret whatsapp-packet-ai-worker whatsapp-packet-ai-consumer].include?(name.split("/").first)
end

def prerequisite_step(name)
  wa_postcutover?(name) ? "Verify signed WA post-cutover database certificate" : "Verify signed Phase A recovery certificate"
end

def phase_b(job, name)
  guards = job.fetch("steps").select { |step| step["name"] == prerequisite_step(name) }
  check(guards.size == 1, "missing unique signed recovery gate: #{name}")
  guard = guards.first
  check(!guard.key?("if") && !guard.key?("continue-on-error"), "conditional or nonfatal recovery gate")
  commands = active(guard)
  check(commands.first == "set -euo pipefail" &&
    commands.count { |line| line.match?(/\Abash scripts\/#{wa_postcutover?(name) ? "check-wa-postcutover-db-certificate" : "check-indusfood-phase-a-certificate"}\.sh "\$[A-Z_]+" "\$[A-Z_]+"\z/) } == 1,
    "missing executable recovery gate")
  steps = job.fetch("steps")
  write = steps.index { |step| active(step).any? { |line| line.include?("supabase functions deploy ") } }
  check(!write || steps.index(guard) < write, "recovery check must precede write")
end

def phase_a(data)
  jobs = data.fetch("jobs")
  check(jobs.fetch("preflight").fetch("if") == "inputs.certify_existing != true", "recovery may enter preflight")
  check(jobs.fetch("deploy").fetch("if") == "github.event_name == 'workflow_dispatch' && inputs.deploy == true && inputs.certify_existing != true", "recovery may deploy")
  job = jobs.fetch("certify_existing")
  check(job["if"] == "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main' && inputs.certify_existing == true && inputs.deploy == false && inputs.indusfood_cutover == true", "unsafe recovery condition")
  check(job["environment"] == "supabase-production-readonly" && !job["needs"] && !job["continue-on-error"], "wrong recovery environment")
  check(job["permissions"] == {"contents"=>"read","actions"=>"read","attestations"=>"write","id-token"=>"write"}, "unexpected recovery scopes")
  check(!job.key?("env"), "recovery credentials must be step-scoped")
  steps = job.fetch("steps")
  check(steps.size == 6 && steps.none? { |s| s.key?("if") || s.key?("continue-on-error") }, "unexpected recovery steps")
  check(steps[0]["uses"] == "actions/checkout@93cb6efe18208431cddfb8368fd83d5badbf9bfd" && steps[0]["with"]["persist-credentials"] == false, "unsafe checkout")
  check(active(steps[1]) == ["ruby scripts/check-indusfood-phase-a-recovery.rb"], "missing recovery contract")
  check(active(steps[2]) == ['set -euo pipefail','bash scripts/install-locked-supabase-cli.sh "$CLI_VERSION"','export PATH="$PWD/.github/supabase-cli/$CLI_VERSION/node_modules/.bin:$PATH"','test "$(supabase --version)" = "$CLI_VERSION"'], "wrong CLI installer")
  check(active(steps[3]) == ["bash scripts/certify-indusfood-phase-a-readonly.sh"], "wrong recovery implementation")
  check(steps[3]["env"].keys.sort == %w[GH_TOKEN RELEASE_SHA SUPABASE_DB_URL SUPABASE_PROJECT_REF], "unexpected recovery credentials")
  check(steps[4]["with"]["predicate-type"] == "https://appverse.dev/attestations/indusfood-phase-a-recovery/v1", "wrong predicate type")
  check(steps[4]["uses"] == "actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6" && steps[4]["with"]["subject-path"] == "phase-a-recovery-certificate.json" && steps[4]["with"]["predicate-path"] == "phase-a-recovery-certificate.json", "unsigned recovery")
  check(steps[5]["uses"] == "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02" && steps[5]["with"]["if-no-files-found"] == "error", "missing evidence publication")
end

def reject_mutation
  begin
    yield
  rescue ArgumentError
    return
  end
  raise "unsafe mutation accepted"
end

a = YAML.safe_load(File.read(".github/workflows/production-migration-release.yml"), aliases: false)
phase_a(a)
[1, 2, 3].each do |i|
  copy = Marshal.load(Marshal.dump(a))
  copy["jobs"]["certify_existing"]["steps"][i]["run"] = "# disabled"
  reject_mutation { phase_a(copy) }
end
[1, 2, 3, 4, 5].each do |i|
  copy = Marshal.load(Marshal.dump(a))
  copy["jobs"]["certify_existing"]["steps"][i]["if"] = false
  reject_mutation { phase_a(copy) }
end
copy = Marshal.load(Marshal.dump(a))
copy["jobs"]["deploy"]["if"] = "inputs.deploy == true"
reject_mutation { phase_a(copy) }
%w[submit-central-scan whatsapp-content-interpret whatsapp-packet-ai-worker catalogue-media-promote catalogue-ai-copy buyer-genie-ai-order-parse whatsapp-packet-ai-consumer].each do |name|
  data = workflow(name)
  %w[preflight deploy].each do |key|
    job = data.fetch("jobs").fetch(key)
    phase_b(job, "#{name}/#{key}")
    copy = Marshal.load(Marshal.dump(job))
    step = copy["steps"].find { |s| s["name"] == prerequisite_step(name) }
    step["run"] = step["run"].lines.map { |l| "# " + l }.join
    reject_mutation { phase_b(copy, name) }
    copy["steps"].delete(step)
    reject_mutation { phase_b(copy, name) }
    disabled = Marshal.load(Marshal.dump(job))
    disabled["steps"].find { |s| s["name"] == prerequisite_step(name) }["if"] = false
    reject_mutation { phase_b(disabled, name) }
  end
end
# The three WA lanes use a separate, manual-only signed certification
# workflow; the other historical Phase B prerequisite contracts remain intact.
def wa_db_contract(data)
  trigger = data.fetch("on", data[true])
  check(trigger.keys == ["workflow_dispatch"], "WA prerequisite must be manual only")
  check(trigger.fetch("workflow_dispatch").fetch("inputs").keys == ["release_sha"], "WA prerequisite has unexpected inputs")
  check(data.fetch("permissions") == {"contents"=>"read","actions"=>"read","attestations"=>"read"}, "unexpected global WA scopes")
  jobs = data.fetch("jobs")
  check(jobs.keys == ["certify"], "unexpected WA prerequisite jobs")
  job = jobs.fetch("certify")
  check(job["if"] == "github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch'", "WA prerequisite must use protected main")
  check(job["environment"] == "supabase-production-readonly" && !job.key?("env") && !job["continue-on-error"], "wrong WA observer boundary")
  check(job["permissions"] == {"contents"=>"read","actions"=>"read","attestations"=>"write","id-token"=>"write"}, "unexpected WA signing scopes")
  steps = job.fetch("steps")
  check(steps.size == 5 && steps.none? { |step| step.key?("if") || step.key?("continue-on-error") }, "conditional WA prerequisite step")
  check(steps[0]["uses"] == "actions/checkout@93cb6efe18208431cddfb8368fd83d5badbf9bfd" && steps[0]["with"]["persist-credentials"] == false, "unsafe checkout")
  check(active(steps[2]) == ['bash scripts/check-wa-postcutover-db-certificate.sh "$RELEASE_SHA"'], "wrong WA prerequisite implementation")
  check(steps[2]["env"].keys.sort == %w[GH_TOKEN RELEASE_SHA SUPABASE_DB_URL SUPABASE_PROJECT_REF], "unexpected WA prerequisite credentials")
  check(steps[3]["uses"] == "actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6" && steps[3]["with"]["predicate-type"] == "https://appverse.dev/attestations/wa-postcutover-db/v1" && steps[3]["with"]["subject-path"] == "wa-postcutover-db-certificate.json" && steps[3]["with"]["predicate-path"] == "wa-postcutover-db-certificate.json", "unsigned WA prerequisite")
  check(steps[4]["uses"] == "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02" && steps[4]["with"]["if-no-files-found"] == "error", "missing WA evidence")
end
wa = YAML.safe_load(File.read(".github/workflows/wa-postcutover-db-certification.yml"), aliases: false)
wa_db_contract(wa)
[1, 2, 3, 4].each do |i|
  copy = Marshal.load(Marshal.dump(wa))
  copy["jobs"]["certify"]["steps"][i]["if"] = false
  reject_mutation { wa_db_contract(copy) }
end
copy = Marshal.load(Marshal.dump(wa))
copy["jobs"]["certify"]["environment"] = "supabase-production"
reject_mutation { wa_db_contract(copy) }
check(system("bash", "-n", "scripts/check-wa-postcutover-db-certificate.sh"), "WA prerequisite script syntax")
check(system("python3", "scripts/tests/test-wa-postcutover-db-evidence.py"), "WA evidence regression failed")
puts "Historical Phase A recovery and scoped WA post-cutover signed prerequisite contracts passed"
