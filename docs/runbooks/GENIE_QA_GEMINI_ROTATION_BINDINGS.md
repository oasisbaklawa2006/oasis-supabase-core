# QA Gemini rotation execution handoff

Protected read-only run [47654880086](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/47654880086)
passed on `62f0248e2390c49457536755eca8f28d82bf1d23`. Artifact `15990226408`
contains the sanitized preflight comparison. The artifact JSON SHA-256 is
`539d22dd93c4a024bbffa8a7b2c45a6549ad084b3036a77e2dd4f8bbe57deb92`.
The candidate matched its existing proof for project `gen-lang-client-0476206640`.
The artifact predicts the result; it records the paid key still installed in QA.

Compare the following after a separately approved owner replacement of
`GEMINI_API_KEY` in QA project `skhpmltfjgqitntkmclb` during a frozen writer
window. Preserve the prior key securely for reconciliation. Observe the results
after one write before considering any retry or rollback.

| Binding | Expected result |
| --- | --- |
| Held aggregate | `f309b0735135377468dd1f54f11992cd469ff32ede483bc1fb2a2e46ec092788` |
| Protected approval reference | `Core#495:QA-PARSER-APPROVED:7454572538` |
| Protected credential tag | `a0ecc05715b45238cac52066374349b709203a5ab5212ffedd963596f6626f3f` |
| Exact function versions | gateway19, OTP27, bridge25, parser9 |
| Parser pin | `06a7ce0c-6c54-4198-a915-021d63549a2f:9:87e9df117c7f65172f7a4e484fdc2e9820981b9e35233bb96e1e80556b8a4e1e` |

After the independent source review and owner merge, obtain a fresh independent
Core #495 writer approval binding the actual merged SHA, the preflight run,
artifact and digest above, the exact QA project, and the single key replacement.
Confirm that both temporary access settings are absent. Replace the key only
from the QA project secrets page. Verify the observed metadata and held baseline
before any workflow can activate parser access.

Promote the already staged candidate digest to `GENIE_QA_GEMINI_APPROVED_DIGEST`
in the protected environment without printing it. Set
`GENIE_QA_GEMINI_APPROVAL_REFERENCE` and `GENIE_QA_APPROVED_CREDENTIAL_TAG` to the
reviewed values. Set `GENIE_QA_AUDIO_DIAGNOSTIC_PARSER_BUNDLE` and
`GENIE_QA_ROTATED_NEGATIVE_PARSER_BUNDLE` to the parser pin in the table.
The historical smoke's pin and spent rows stay in place. Set the two diagnostic
recipient variables from the tested owner public key and fingerprint.

The updated protected audio `mode=preflight` independently checks the actual
key, inventory, table fingerprints, fixed post-replacement versions, fresh
free-tier custody comment and owner key. If it passes, the reviewer may approve
the separately bounded one-WAV execution. The held negative HTTP workflow now
accepts exactly the post-rotation baseline with the same denial and scratch
cleanup checks. Workflow changes do not deploy a parser or reopen a spent smoke
window. A final six-slot certification still requires a reviewed WAV repair,
new held baseline, and a separate immutable reservation.
