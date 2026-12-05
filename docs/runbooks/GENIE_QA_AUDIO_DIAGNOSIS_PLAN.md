# Focused audio diagnosis after the spent follow-up

Status: **offline investigation and source proposal only**, Core #495. This
does not authorize provider calls, new attempts, database/secret changes,
deployment, a replacement fixture, or release acceptance. No third-attempt
route, SQL, workflow dispatch or new run UUID is added. Both spent rows stay
in place under the [single-follow-up contract](GENIE_QA_SINGLE_FOLLOWUP_AUTHORITY.md).

## What has actually been established

On current frozen Core main `e745ad9899671ede8ba0f9f4d5002f847755e4f6`, paid
follow-up [47565221196](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/47565221196)
passed preparation/company isolation, seven denials, text A/B, PNG and PDF.
WAV returned a valid one-line result, with the expected quantity and canonical
unit, but a different product name after trim/casefold normalization. The
bounded diagnostic was:

`QA_SYNTHETIC_LINES_MISMATCH:order.wav:product:actual_count=1:expected_count=1`

No actual product name or provider response body was retained. Its spelling
cannot be recovered from that diagnostic. XLSX and consumed-slot replay were
not reached. The earlier kilogram alias repair did not resolve product
extraction. There is no evidence-backed product alias or prompt repair yet.

The finalizer reached `QA_SMOKE_PROBE_NOT_CERTIFIED` after unconditional
revocation, own-identity cleanup and exact held-inventory checks. Independent
post-run readback confirmed all 17 fingerprints unchanged, original users3 /
sessions1 / smoke users0, original row unchanged, follow-up mask31 retained,
and unchanged function identities/code hashes/JWT settings. Counters advanced
by the expected two temporary-setting events to gateway18/OTP26/bridge24/parser8.
These counters are evidence; this proposal does not update protected pins.

| Retained evidence | Value |
| --- | --- |
| Original row SHA, mask31 | `509b5a5bc53ba7179e55b6e989ffff6340462209f5fb0b6cdea349ac9d14d8bc` |
| Follow-up row SHA, mask31 | `b247f51aab6a0795921d59c296881e6e9fc1384e394584bd628f331c5f8a266f` |
| Lifecycle artifact | `15952146299` |
| Intent / revocation artifacts | `15951656906` / `15952151683` |
| Full held negative gate | `47563713803`, same exact main |

## Offline inspection and reproducible input binding

The exact artifact15857093375 from fixture run47368799420 was downloaded and
verified without any provider call. Its staging source
`a436b60062f4dc15ac7b105e8043f38c95b6576d` invokes espeak en-in, speed135,
with `Synthetic Genie Cashew nine kilograms`. The text oracle expects product
`Synthetic Genie Cashew`, quantity9, unitkg. The source strings agree.

| Integrity / signal property | Observed |
| --- | --- |
| Manifest SHA256 | `ab93b082de284bcb73b1b604eb7413bce5aa0ca89fa852b4f8d057c4e836773e` |
| WAV SHA256 | `3c747d305da3859663f5f71c77113b20b8bba8dcbc7eeb45b6fb7661e84d92bc` |
| Canonical WAV request SHA256 | `6c2444ff8e12c5b3bb9a2788b0f6f4821660f6cad57571ef946e8a06ee7b0567` |
| PCM format | mono, 16-bit, 22050Hz, 72917 frames |
| Duration | 3.306893424 seconds |
| Peak / RMS | 25046 / approximately -20.655849dBFS |
| Full-scale samples | 0 |

The request SHA matches the sanitized request-plan artifact and **both live
retained ledger rows**, so the inspected audio is bound to the failed requests.
Valid bytes and an unclipped nonzero signal do not prove speech intelligibility.
The owner listened to this exact recording and reported **all words sound
clear**, then supplied the transcript `synthetic genie cashew 9 kilograms`.
That agrees with the intended words. This is an owner listening assessment,
not an ASR result or evidence of what Gemini returned. There is currently no
evidence supporting a replacement fixture solely to obtain a passing result.

Run the credential-free inspector against the downloaded approved artifact:

```sh
python3 scripts/genie-qa/parser_audio_fixture_audit.py /path/to/reviewed-fixture-directory
```

The inspector uses only local files and standard-library signal measurements.
It rejects changed manifests/audio, unsupported PCM, truncated files, oversized
or special files, and symlinks. There is no approval/hash override. Its result
explicitly reports `certified=false` and requires listening review. It does not
transcribe, judge pronunciation or call an ASR/model service. Existing smoke
oracles and runtime code are unchanged. CI exercises it on the pinned artifact.

## Existing-response recovery checked first

Read-only AI Studio inspection in the accessible signed-in account found two
projects: Gemini Project and Default Gemini Project. Each Logs dashboard
showed logging Disabled and required billing to expose logs. No failed response
was accessible there. No logging, billing, sharing, project import or credential
setting was changed. The exact project owning the protected QA key was not
identified through this check, so it does not establish that no record could
exist in another account/project. If the owner can identify a different
existing QA provider project with retained logs, review that already-recorded
synthetic request before proposing another call.

Google's [logging documentation](https://aistudio.google.com/docs/logs-datasets)
describes supported request/response logs and project-level availability; its
[data policy](https://aistudio.google.com/docs/logs-policy) describes custody
and retention. Existing storage availability must be observed on the correct
QA project. This source proposal does not enable storage, billing or sharing.

## Proposed focused diagnostic, requiring a new Mission Control decision

The current paid authority is exhausted. An owner deciding to investigate
further must approve a **new, separately reviewed diagnostic contract** before
any runtime implementation or request. This document is not that contract.
The existing paid workflow must not be rerun, either ledger must not be reset,
and the unused XLSX bit must not be used for manual calls.

The proposed first diagnostic is one reproduction of the existing WAV request
with the exact reviewed source/provider request shape. No substitution of
expected text into the media prompt is allowed. The sole difference would be
separately approved capture of the validated synthetic extraction. It must not
change the oracle, fix output in place, grant certification, or add retry loops.
The new contract must specify an enforceable provider cap, upstream-attempt
limit, exact source/fixture/request hashes, access/custody/retention controls,
cleanup, independent review, environment approval and immutable audit evidence.
There is no proposed database schema or live activation in this change.

Before approving that capture, decide and enforce who can read it, where it
can be stored, how it is protected and its deletion deadline. Public logs, PR
comments, ordinary CI artifacts and main are unsuitable for the exact returned
product text without explicit privacy approval. Exclude credentials, headers,
session data and unrelated provider bodies. The planned record needs only
the source/request binding, validated synthetic product/quantity/unit result,
oracle comparison and retention metadata. Bind any capture to the approved
synthetic WAV request so a caller cannot use it to collect customer evidence.
No capture helper is connected to the current smoke runner by this proposal.

## Choose the repair from evidence

| Finding | Next source candidate |
| --- | --- |
| Human review finds unclear product speech | Prepare a clearly spoken, representative synthetic recording and independently reviewed transcript; retain the original failed fixture and evidence. A new fixture is new coverage, not a retrospective PASS. |
| Speech is clear; diagnostic extraction changes/omits product wording | Reproduce the observed mismatch offline. Evaluate a minimal audio-specific extraction repair against positive and misleading/ambiguous cases, preserving strict product/quantity/unit behavior. |
| Direct extraction remains unreliable on reviewed audio | Evaluate an explicit transcription-then-extraction design with transcript review and measured cost, latency and accuracy. This adds a stage and is not presumed to solve recognition. |
| Returned product differs only in a potentially legitimate spelling | Independent domain review must decide the intended contract. Do not add a fixture-specific fuzzy alias to force PASS. |

Any source repair needs independent review and its own approved QA deployment
and diagnostics before full certification. Acceptance still requires all six
strict positives, denials, replay, isolation, mask63, complete cleanup and
preservation evidence, plus Core495 acceptance under an actually authorized
future contract. Track2 production WhatsApp and Buyer physical-device UAT
remain held throughout this investigation.
