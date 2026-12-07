# One-case encrypted audio diagnostic — operator handoff

Status: source candidate under the [accepted contract](GENIE_QA_AUDIO_DIAGNOSTIC_CONTRACT.md),
Core #495. Independent acceptance is
[comment7445456857](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/495#issuecomment-7445456857).
Its authorization is **SOURCE-IMPLEMENTATION-ONLY, provider requests0 now**.
Merging this implementation does not authorize dispatch, provider spend or
Track1 acceptance. No hosted mutation or provider call is needed for source tests.

The credential and function versions below are the expected post-rotation
values from the [verified comparison](GENIE_QA_GEMINI_ROTATION_BINDINGS.md).
Verify the observed QA state with the read-only preflight after replacement.

## Implemented bounds

- Exact QA project `skhpmltfjgqitntkmclb`, direct verified TLS, current main only,
  dispatch/trigger actor `oasisbaklawa2006`, initial run attempt only, protected
  `genie-qa-bootstrap` reviewer `dineshmutrejabackup-cmd`, shared QA concurrency lock.
- One source-fixed diagnostic UUID `f1c90625-0153-4e59-a896-5d3cc2a5112d` and one
  WAV parser invocation, at most three inherited upstream attempts. No transport
  retry, workflow rerun or slot refund. The retained singleton cannot be deleted,
  truncated, reset or replaced. All other digests, buyers, companies and old runs
  are denied by the existing service-role-only reservation RPC signature.
- The private QA candidate SQL creates only the one-case authority and narrowly
  replaces the reservation RPC. Both old mask31 rows remain unchanged; the old
  follow-up's remaining column-update privilege is revoked and its row is fully
  frozen. No canonical migration, Edge deployment or production change.
- The original parser/provider files are hash-bound and live function IDs/code/
  JWT flags remain exact. Starting versions are gateway19/OTP27/bridge25/parser9;
  only precisely recorded own setting POST/DELETE events can advance them twice.
  The existing full-smoke pin/configuration is not changed by this implementation.
- Compatibility with the unchanged pinned parser's two-UUID policy uses the one
  disposable buyer plus standard nil UUID `00000000-0000-0000-0000-000000000000`.
  The nil UUID is never provisioned, must be absent from Auth during preflight and
  activation, and is denied by the exact one-buyer reservation RPC. This grants
  no second eligible principal. Offline CI sends the Python-generated policy
  through the actual pinned TypeScript parser gate and tests nil reservation denial.
- Every workflow step has a timeout. The 90-minute job exceeds the complete
  worst-case 75-minute diagnosis path, including the finalizer's full ten minutes
  plus kill grace and all artifact steps. The separate <=19-minute access/session
  bound, one-hour approval and one-use quota are unchanged; extra job time is not
  extra provider authority.
- Hash-pinned manifest/WAV/request from the original approved fixture. No added
  expected transcript, product hint, oracle alias, model or prompt change.
- Owner RSA3072+ public key fingerprint is independently bound. Validated exact
  synthetic lines are AES256GCM encrypted in memory, with an RSA-OAEP-SHA256
  wrapped data key. Only ciphertext goes into its one-day artifact. Key, nonce,
  source/request/run binding and tamper rejection are covered by tests. No private
  key, plaintext model output, header, service credential or session is uploaded.
- A harmless artifact verifies native <=24h expiry before possible provider use.
  Actual ciphertext expiry/provenance is checked after upload and retained as
  nonsensitive metadata. Physical backup purge follows host policy; this does not
  promise instant physical erasure. The owner keeps any decrypted copy no longer
  than the same deadline; the provided viewer creates no plaintext file.
- Revocation digest proof is uploaded **before** activation. One disposable buyer
  is verified in the existing approved synthetic company. Access activates while
  the staged budget row remains invisible, then the one-case row commits only
  after readbacks. All failures lead to the always-run scoped finalizer. A separate
  expired-run recovery mode performs no DDL, provisioning or parser invocation.
  Revocation validates only owned setting digests, so unrelated Gemini/held-state
  drift cannot prevent their removal. Strict credential/inventory checks still
  run after cleanup and prevent acceptance when that drift exists.

The strict current-before catalog is `e7fcc6e056918c186b77a6ca73dd0d7fb28f10afd4779baef7300641aa22b155`.
The local PostgreSQL-derived after catalog is `969887f08ba7fdcae014af34f1bf819d633f1bd5bb01aab774c8f1d25f4368b4`.
Both old row hashes, the held secret inventory hash, and all 17 protected table
fingerprints are exact pins. Installed, spent, partial or unknown authority is
reconciliation-only; preflight does not reopen it.

## Owner preparation after source review and merge

Use an interactive terminal on the owner's computer, with Python cryptography
installed from the trusted OS distribution. Do not use CI, Cloud Shell or paste
private credentials into this chat. The local helper refuses CI and noninteractive
channels. It also refuses key generation inside a Git checkout or UNC location.
On the current Windows machine the tested interpreter is WSL Ubuntu's
`/usr/bin/python3` with the distribution `python3-cryptography` package.

```sh
python3 scripts/genie-qa/parser_audio_diagnostic_owner.py generate-key /local/owner/private/qa-audio
```

Choose a new private directory outside Git. The helper prompts locally for a
matching passphrase of at least16 characters, saves an encrypted PKCS8 private
key and public PEM, and reloads the stored key to decrypt a harmless test. Keep
the private file and passphrase on the owner's computer. Only after the successful
test and independent review configure these protected QA environment variables:

| Variable | Exact source or value |
| --- | --- |
| `GENIE_QA_AUDIO_DIAGNOSTIC_RECIPIENT_PUBLIC_KEY` | Contents of generated `recipient-public.pem` only |
| `GENIE_QA_AUDIO_DIAGNOSTIC_RECIPIENT_SHA256` | Printed public DER fingerprint |
| `GENIE_QA_AUDIO_DIAGNOSTIC_PARSER_BUNDLE` | `06a7ce0c-6c54-4198-a915-021d63549a2f:9:87e9df117c7f65172f7a4e484fdc2e9820981b9e35233bb96e1e80556b8a4e1e` |

### Verify actual key/project custody without disclosing the key

The prior read-only UI inspection did not establish which project owns the held
QA credential. Free tier shown for unrelated/generic keys is not sufficient.
The owner selects the actual candidate key row and its project ID in AI Studio,
then runs locally:

```sh
python3 scripts/genie-qa/parser_audio_diagnostic_owner.py prove-provider-key --project-id ACTUAL_PROJECT_ID
```

The key is entered hidden into the local terminal, never sent by this helper.
It prints a random nonce and a domain-separated HMAC proof using the candidate's
SHA256 as key. Neither the candidate key nor its digest is printed. Protected
preflight verifies this proof against its already approved secret digest, while
the existing credential tag and live Management API digest remain pinned. The
proof establishes matching key material; independent review must still verify
that the selected row belongs to the named project and has the actual cap.

The independent owner posts an unedited Core #495 custody comment containing
`QA-AUDIO-PROVIDER-CUSTODY-REVIEWED`, the fixed credential tag, actual
`provider_project`, helper `key_project_binding_nonce` and `key_project_binding_proof`,
`key_project_binding=reviewed`, `cap_enforcement=reviewed`,
`provider_retention_reviewed=true`, and a nonsensitive HTTPS `proof_reference`
to the correct AI Studio/Cloud Console metadata (no key/token/auth query).
The comment is valid for up to 24 hours. The rotated binding accepts only
Default Gemini Project `gen-lang-client-0476206640` with
`billing_mode=free-tier-billing-disabled` and `provider_cap_inr=0`. Verify the
project and billing state before posting the comment.
Do not enable billing, logging or sharing to manufacture that evidence.

## Protected preflight and separate execution

1. Run **Genie QA one-case encrypted audio diagnostic (protected manual)**,
   `mode=preflight`, actual merged `release_sha`, custody comment ID and blank
   authorization/execution/preflight/recovery inputs. An independent environment
   approval remains required. This mode uses read-only database connections and
   metadata/fixture reads only. Missing pins, key proof or cap evidence fail before
   live QA mutation. Inspect the successful immutable preflight artifact.
2. The independent owner reviews that artifact and posts a fresh unedited Core495
   execution comment. Exact required lines are enforced in
   `parser_audio_diagnostic_controls.execution`: exclusive writer/main freeze;
   `QA-AUDIO-ONE-CASE-DIAGNOSTIC-APPROVED`; accepted contract/hash; actual merged SHA;
   exact preflight run/artifact; fixed diagnostic UUID/request SHA; recipient
   fingerprint; provider custody comment/project/cap; one invocation/three upstream
   attempts; encrypted capture/24h; owner decryption test; synthetic/Gemini only;
   retention reviewed/provider controls frozen; real UTC expiry <=1h from posting.
   Preparation needs >=30min remaining, with subsequent setup/commit margins
   enforced separately. No placeholders, edited comments or conflicting bindings.
3. Dispatch `mode=diagnose` from `oasisbaklawa2006` on that same main with
   `authorization=AUTHORIZE-GENIE-QA-AUDIO-ONE-CASE-DIAGNOSTIC`, custody/execution
   comment IDs and exact successful preflight run/artifact IDs. Obtain independent
   environment approval promptly. The workflow verifies prior provenance/content,
   retains durable intent, applies only reviewed literal-hash SQL, provisions its
   buyer, retains revocation proof, activates the single case, captures ciphertext,
   always cleans up and verifies actual artifact expiry. No active mutable secrets
   or sessions cross into the probe step except its one disposable bearer.
4. Verify all steps and cleanup/readback evidence. `QA_AUDIO_CAPTURE_AND_CLEANUP_PASS`
   means **diagnostic capture reconciled, not Track1 certification**, regardless of
   `oracle_matches`. Product mismatch is captured successfully instead of discarding
   its name. Invalid responses/encryption errors still consume the attempt and stop.
5. Verify the encrypted artifact's run, source SHA, actual <=24h expiry and its
   canonical envelope SHA256 in the successful final readback. The owner decrypts
   locally with the encrypted private key, its hidden passphrase and those verified
   release/ciphertext hashes:

```sh
python3 scripts/genie-qa/parser_audio_diagnostic_owner.py decrypt qa-audio-result.enc.json \
  --private-key /local/owner/private/qa-audio/owner-private.encrypted.pem \
  --release-sha VERIFIED_MERGED_SHA --ciphertext-sha256 VERIFIED_FINAL_ENVELOPE_SHA256
```

The viewer verifies recipient, source/request/run binding, schema and comparison
metadata before displaying escaped JSON in the owner terminal. Do not redirect it
to a persistent file or post the actual product text into Git/public comments.
The observed result then informs the independently reviewed audio repair.

## Cancellation or failed cleanup

Never rerun `diagnose`. Preserve intent/revocation/ciphertext evidence and reconcile
read-only first. If the one-case row exists, it must be expired and bound to the
original GitHub diagnosis run before recovery. If seed did not commit, the retained
digest proof can still revoke only its matching settings; absent proof requires
those settings already absent. Artifact-only recovery of a terminal run need not
wait for policy expiry: without a committed reservation row the pinned parser
cannot reserve or reach the provider. It can only revoke settings and clean owned
identities under fresh cleanup approval. The expired-row requirement covers runs
that could have issued a provider request. Foreign settings are never deleted.

A fresh independent cleanup comment requires `QA-PARSER-EXCLUSIVE-WINDOW`,
`QA-AUDIO-DIAGNOSTIC-CLEANUP-APPROVED`, current `release_sha`, original
`original_release_sha`, `original_run`, fixed `diagnostic_run_id`, exact
`revocation_artifact` or literal `none`, and valid <=1h UTC expiry with >=2min left.
Dispatch `mode=recover`, `authorization=AUTHORIZE-GENIE-QA-AUDIO-DIAGNOSTIC-CLEANUP`,
the comment and terminal original run ID, optional retained revocation artifact;
leave preflight IDs blank. Environment review remains mandatory. It can reconcile
only owned settings/users and preservation. It cannot create a row, reactivate,
probe, restore quota or certify extraction. Uncertain source/version outcomes
remain explicitly unaccepted after scoped cleanup.

The existing parser, fixture, model, oracle and production controls are unchanged.
Both historical rows remain retained. Track1 still needs a reviewed actual repair
and independently authorized complete certification; Track2 WhatsApp production
and Buyer device UAT remain held.


## Fresh reservation on the verified QA v14 inventory

The protected diagnostic first needs a successful read-only preflight at current
main. The independent execution comment includes the original owner-encryption
fields plus QA-AUDIO-FRESH-WAV-V14-APPROVED, the exact parser_bundle pin and
billing_mode=free-tier-billing-disabled. The workflow preserves the existing
spent rows and uses a separate single-use one-WAV reservation. The fixture,
recipient fingerprint and one-day ciphertext retention checks still apply.
For local decryption at the execution checkout, invoke the existing owner
helper with QA_AUDIO_FRESH_WAV=true. Verify the ciphertext hash against the
successful run's final evidence and use the original encrypted private key.

A new preflight can attest an already installed fresh-WAV table when the
exact catalog matches and no reservation row exists. Execution rechecks that
catalog and emptiness under lock before provisioning. Any existing reservation
row requires reconciliation through the separately authorized recovery path.

The v19 diagnostic uses a separate one-use reservation and the exact held
v19 inventory. Its execution comment adds QA-AUDIO-FRESH-WAV-V19-APPROVED
and binds the verified v19 parser bundle. Use QA_AUDIO_V19=true with the
owner helper when decrypting the new ciphertext. Prior artifacts keep their
original binding and decryption mode.
