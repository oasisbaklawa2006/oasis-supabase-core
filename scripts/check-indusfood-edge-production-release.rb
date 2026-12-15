#!/usr/bin/env ruby
require "yaml"
require "digest"

BASELINES = {
  "submit-central-scan" => ["40", "000c85a6db500095794ddf3e7f90a851b6aa91602bee278a5965c5f808812a68"],
  "whatsapp-content-interpret" => ["29", "0ce248b7b5764ee20da602649ccbc93ff52bb2645b2ff12a45379bef4fa40b59"],
}.freeze

def gate(condition, message)
  raise ArgumentError, message unless condition
end

def active_lines(step)
  step.fetch("run").lines.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
end

def find_step(job, name)
  matches = job.fetch("steps").select { |step| step["name"] == name }
  gate(matches.length == 1, "missing or duplicate step: #{name}")
  matches.first
end

# These fingerprints bind the complete ordered, active shell body of each named
# release guard, not mere token presence. A change requires an explicit review
# of the complete command and its control flow. Commented or removed commands,
# including either migration count check and repeated probe checks, change the
# fingerprint. Do not copy unreviewed workflow text into this allowlist.
GUARD_DIGESTS = {
  "submit-central-scan" => {
    "contract" => {
      "Reject non-main dispatch before checkout" => "41848929221ce078a3a6298b8a575791f210236c177b0aa76aa84cf1e1f13342",
      "Verify source and JWT contract" => "d0124b1ab768c135a5cecad3cab20ee6f4932080239be3acf1d0d75268ea953d",
    },
    "preflight" => {
      "Bind exact main and explicit signoffs" => "53c80c5b6a09108afb5121335691d81bd04945ea901f9490756103eba5a9559c",
      "Verify signed Phase A recovery certificate" => "56ff2838dfe5da9b7308d8ffc935c301a8ea0dee266a37fc251914134161deab",
      "Install locked Supabase CLI" => "ea21f9998299c7653d6b0f61007552317a4392ad68327b8573d1f8d96e3db5a6",
      "Pin live version and capture full rollback closure" => "03a728ddc2d083c168c5099b2a6d604d28c4cbfb956f628dc37234b947d28757",
      "Publish reviewable rollback identity" => "c18d5ebe1859f3c87101c0fcbcb1b3a4dc5b151a20f76bbedab93cf12dbae9a2",
    },
    "deploy" => {
      "Verify signed Phase A recovery certificate" => "e1f20bbb41e74ba3c6d7ce51d971f27fbaadcd2d916d58f877b521d0d0eeaabd",
      "Bind independently reviewed read-only preflight" => "9cba6151b29f01b15e903516b3cdf343902b475b3bc7c6e08261a1464e67865c",
      "Install locked Supabase CLI" => "ea21f9998299c7653d6b0f61007552317a4392ad68327b8573d1f8d96e3db5a6",
      "Recheck exact reviewed source, rollback and live baseline" => "67bef7aa30bac36ef3fcf4af74bc57e3727f4c3aa0b661785ad75f6d9e8a2cc8",
      "Record exact deployment intent before any write" => "40be6ade923e3706c453aa0f3ed86c9667cb821b50cf27317a3945df8cfaad1d",
      "Deploy submit-central-scan only" => "06662c9d71f58e33ac3baa4af1b97e383afd029893ac4198710fffaa89f78b43",
      "Verify active version and JWT" => "bd56c6accf08a6da82d2c5ea7adc85a157bec336cd646f7f70fed27a67aeff15",
      "Bind candidate manifest to deployed bundle" => "4b09226fab94f97d84b9eec9c8a51493debbbbfe7093dd2c1199d2aee234570a",
      "Verify deployed source closure and stable metadata" => "d3da0e8c96e0051c20da97ca2d1d2cc3881a25434ee25b98103c4c3b50416b3e",
      "Verify anonymous and invalid JWT rejection without business writes" => "df33b900248f2d752d6cd6d502bbde88900db5ad93281c18228aeea2244e4619",
    },
    "verify_existing" => {
      "Verify signed Phase A recovery certificate" => "e1f20bbb41e74ba3c6d7ce51d971f27fbaadcd2d916d58f877b521d0d0eeaabd",
      "Verify original named deployment and reviewed rollback artifact" => "c714b8754f1f5f268960ccf0bee66ec2d1629cbd7c7fc6be3f3cb2aef19282b8",
      "Bind recovery to exact original intent and verified rollback" => "9b2ef0b71b3d93d7c054555a2330706ce1d94990c8dbc589cb8d7b633bbbe521",
      "Install locked Supabase CLI" => "ea21f9998299c7653d6b0f61007552317a4392ad68327b8573d1f8d96e3db5a6",
      "Verify active version and JWT" => "bd56c6accf08a6da82d2c5ea7adc85a157bec336cd646f7f70fed27a67aeff15",
      "Verify deployed source closure and stable metadata" => "d3da0e8c96e0051c20da97ca2d1d2cc3881a25434ee25b98103c4c3b50416b3e",
      "Verify anonymous and invalid JWT rejection without business writes" => "df33b900248f2d752d6cd6d502bbde88900db5ad93281c18228aeea2244e4619",
    },
  },
  "whatsapp-content-interpret" => {
    "contract" => {
      "Reject non-main dispatch before checkout" => "41848929221ce078a3a6298b8a575791f210236c177b0aa76aa84cf1e1f13342",
      "Verify source and JWT contract" => "db91025aacc3e9bf0299e75b37dae925b0e75aadf735e0ce955e4c44e88079da",
    },
    "preflight" => {
      "Bind exact main and explicit signoffs" => "53c80c5b6a09108afb5121335691d81bd04945ea901f9490756103eba5a9559c",
      "Verify signed WA post-cutover database certificate" => "256ce34e8e0f00f8043c21de2528a8845a3d0ff34c01384b5b94af971b97ec8c",
      "Install locked Supabase CLI" => "ea21f9998299c7653d6b0f61007552317a4392ad68327b8573d1f8d96e3db5a6",
      "Pin live version and capture full rollback closure" => "3df204d4c8ca700f1184067cacfc9091f7e289f64d14fe6e613d4177b5eda0ea",
      "Publish reviewable rollback identity" => "c18d5ebe1859f3c87101c0fcbcb1b3a4dc5b151a20f76bbedab93cf12dbae9a2",
    },
    "deploy" => {
      "Verify signed WA post-cutover database certificate" => "378039e02de01bb8cb6edbd9281d3f5ac5d0359dffd5c21b8a453921416d3bdc",
      "Bind independently reviewed read-only preflight" => "aabaf507516e3575619edead9ec605cd7136c60fc0ae48d17a3486fc114d8f30",
      "Install locked Supabase CLI" => "ea21f9998299c7653d6b0f61007552317a4392ad68327b8573d1f8d96e3db5a6",
      "Recheck exact reviewed source, rollback and live baseline" => "4d0dbaae2f6f973238f8985aaf7a5680159e3c8b631747a203ea1b01a9a5b5a2",
      "Record exact deployment intent before any write" => "40be6ade923e3706c453aa0f3ed86c9667cb821b50cf27317a3945df8cfaad1d",
      "Deploy whatsapp-content-interpret only" => "65d80559ecc40c4ba1d0ef458762a802e5453c7574ce682c2090c5da777975e7",
      "Verify active version and JWT" => "bd56c6accf08a6da82d2c5ea7adc85a157bec336cd646f7f70fed27a67aeff15",
      "Bind candidate manifest to deployed bundle" => "4b09226fab94f97d84b9eec9c8a51493debbbbfe7093dd2c1199d2aee234570a",
      "Verify deployed source closure and stable metadata" => "d3da0e8c96e0051c20da97ca2d1d2cc3881a25434ee25b98103c4c3b50416b3e",
      "Verify anonymous and invalid JWT rejection without business writes" => "df33b900248f2d752d6cd6d502bbde88900db5ad93281c18228aeea2244e4619",
    },
    "verify_existing" => {
      "Verify signed WA post-cutover database certificate" => "378039e02de01bb8cb6edbd9281d3f5ac5d0359dffd5c21b8a453921416d3bdc",
      "Verify original named deployment and reviewed rollback artifact" => "4cc881446bb69d4f2f24fa8bc6e7b440f1de7b4d68383128e4ffdf97680a1a05",
      "Bind recovery to exact original intent and verified rollback" => "9b2ef0b71b3d93d7c054555a2330706ce1d94990c8dbc589cb8d7b633bbbe521",
      "Install locked Supabase CLI" => "ea21f9998299c7653d6b0f61007552317a4392ad68327b8573d1f8d96e3db5a6",
      "Verify active version and JWT" => "bd56c6accf08a6da82d2c5ea7adc85a157bec336cd646f7f70fed27a67aeff15",
      "Verify deployed source closure and stable metadata" => "d3da0e8c96e0051c20da97ca2d1d2cc3881a25434ee25b98103c4c3b50416b3e",
      "Verify anonymous and invalid JWT rejection without business writes" => "df33b900248f2d752d6cd6d502bbde88900db5ad93281c18228aeea2244e4619",
    },
  },
}.freeze

def guard_digest(step)
  Digest::SHA256.hexdigest(active_lines(step).join("\n"))
end

def verify_guard_steps(jobs, fn)
  GUARD_DIGESTS.fetch(fn).each do |job_name, expected|
    job = jobs.fetch(job_name)
    actual = job.fetch("steps").select { |step| step.key?("run") }.map { |step| step.fetch("name") }
    gate(actual == expected.keys, "missing, extra or reordered executable step in #{job_name}")
    expected.each do |name, digest|
      step = find_step(job, name)
      gate(guard_digest(step) == digest, "active guard changed: #{job_name}/#{name}")
    end
  end
end

def validate(data, fn)
  version, hash = BASELINES.fetch(fn)
  trigger = data.fetch("on", data[true])
  gate(trigger.keys == ["workflow_dispatch"], "manual trigger required")
  inputs = trigger.fetch("workflow_dispatch").fetch("inputs")
  %w[deploy preview_uat_approved rollback_approved cutover_freeze_approved verify_existing].each do |key|
    gate(inputs.fetch(key).fetch("default") == false, "unsafe default #{key}")
  end
  gate(data.fetch("permissions") == {"contents"=>"read", "actions"=>"read", "attestations"=>"read"}, "unexpected global permissions")
  gate(data.fetch("concurrency").fetch("cancel-in-progress") == false, "unsafe cancellation")
  env = data.fetch("env")
  gate(env.fetch("PROJECT_REF") == "tcxvcatsqqertcnycuop" && env.fetch("FUNCTION_NAME") == fn && env.fetch("EXPECTED_LIVE_VERSION") == version && env.fetch("EXPECTED_LIVE_BUNDLE_SHA") == hash, "wrong live identity")
  jobs = data.fetch("jobs")
  gate(jobs.keys.sort == %w[contract deploy preflight verify_existing], "unexpected jobs")
  gate(!jobs.fetch("contract").key?("environment"), "credential-free contract required")
  gate(jobs.fetch("preflight").fetch("needs") == "contract" && jobs.fetch("preflight").fetch("if") == "inputs.verify_existing != true" && jobs.fetch("preflight").fetch("environment") == "supabase-production-readonly", "wrong preflight")
  deploy = jobs.fetch("deploy")
  gate(deploy.fetch("needs") == "preflight" && deploy.fetch("environment") == "supabase-production", "missing protected deployment")
  gate(deploy.fetch("if") == "github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && inputs.deploy == true && inputs.preview_uat_approved == true && inputs.rollback_approved == true && inputs.cutover_freeze_approved == true && inputs.verify_existing != true", "unsafe deployment condition")
  gate(deploy.fetch("permissions") == {"contents"=>"read", "actions"=>"read", "attestations"=>"write", "id-token"=>"write"}, "wrong deploy-only signing scope")
  gate(deploy.fetch("env").fetch("SOURCE_DEPLOY_RUN_ID") == '${{ github.run_id }}', "deploy must bind its own source run")
  gate(!jobs.fetch("preflight").fetch("env").key?("SOURCE_DEPLOY_RUN_ID"), "preflight must not impersonate deployment")
  recovery = jobs.fetch("verify_existing")
  gate(recovery.fetch("env").fetch("SOURCE_DEPLOY_RUN_ID") == '${{ inputs.source_deployment_run_id }}', "recovery must bind original source run")
  gate(recovery.fetch("needs") == "contract" && recovery.fetch("environment") == "supabase-production-readonly", "wrong recovery environment")
  gate(recovery.fetch("if") == "github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && inputs.verify_existing == true && inputs.deploy == false && inputs.rollback_approved == true && inputs.cutover_freeze_approved == true", "unsafe recovery condition")
  jobs.each do |key, job|
    gate(!job["continue-on-error"] && (key == "deploy" || !job.key?("permissions")), "unsafe job override")
    job.fetch("steps").each do |step|
      gate(!step["continue-on-error"], "nonfatal step")
      gate(!step.key?("if") || (key == "deploy" && step["name"] == "Archive sanitized deployment evidence" && step["if"] == "always()"), "conditional mandatory step")
    end
  end
  commands = jobs.values.flat_map { |job| job.fetch("steps").select { |s| s.key?("run") }.flat_map { |s| active_lines(s) } }
  gate(commands.grep(/\bsupabase\s+functions\s+deploy\b/) == [%Q{supabase functions deploy #{fn} --project-ref "$PROJECT_REF" --use-api}], "exactly one named deploy required")
  gate(!commands.any? { |s| s.include?("--no-verify-jwt") || s.match?(/\bsupabase\s+secrets\s+(?:set|unset)/) }, "JWT bypass or secret mutation")
  verify_guard_steps(jobs, fn)
  %w[deploy verify_existing].each do |key|
    jwt = active_lines(find_step(jobs.fetch(key), "Verify anonymous and invalid JWT rejection without business writes"))
    gate(jwt.any? { |line| line.include?('.message == "Missing authorization header"') } && jwt.any? { |line| line.include?('.message == "Invalid JWT"') }, "gateway signature missing")
  end
end

# Credential-free executable mock tests for the same helper used at Phase A and Phase B.
gate(system("bash", "scripts/tests/verify-indusfood-cutover-freeze.sh"), "freeze evidence fixtures failed")

gate(system("ruby", "scripts/check-indusfood-phase-a-recovery.rb"), "Phase A recovery contract failed")
gate(system("python3", "scripts/tests/test-indusfood-phase-a-evidence.py"), "Phase A evidence fixtures failed")

BASELINES.each_key do |fn|
  data = YAML.safe_load(File.read(".github/workflows/#{fn}-production-release.yml"), aliases: false)
  validate(data, fn)
  # Every required active guard is tested as both a commented-out command and a removed command.
  count = 0
  GUARD_DIGESTS.fetch(fn).each do |job, steps|
    steps.each_key do |name|
      original = find_step(data.fetch("jobs").fetch(job), name).fetch("run").lines
      indices = original.each_index.reject { |i| original[i].strip.empty? || original[i].strip.start_with?("#") }
      indices.each do |index|
        [true, false].each do |comment|
          mutated = Marshal.load(Marshal.dump(data))
          step = find_step(mutated.fetch("jobs").fetch(job), name)
          raw = step.fetch("run").lines
          comment ? raw[index] = "# " + raw[index] : raw.delete_at(index)
          step["run"] = raw.join
          rejected = false
          begin
            validate(mutated, fn)
          rescue ArgumentError
            rejected = true
          end
          gate(rejected, "accepted #{comment ? 'commented' : 'removed'} guard #{job}/#{name}:#{index + 1}")
          count += 1
        end
      end
    end
  end
  puts "#{fn}: protected named release contract passed; #{count} negative fixtures rejected"
end
