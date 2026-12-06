# QA Gemini credential rotation candidate

Core #495 [source-only approval](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/495#issuecomment-7454572538)
covers the existing free-tier key on `gen-lang-client-0476206640`. This workflow
predicts the result of replacing only `GEMINI_API_KEY` in the isolated QA project
`skhpmltfjgqitntkmclb`. The artifact carries no key or individual secret digest.
It does not authorize a replacement, an Edge Function deployment, or a provider call.

After independently reviewing and merging the source, the owner stages the
candidate's SHA-256 as `GENIE_QA_GEMINI_ROTATION_CANDIDATE_DIGEST` in the
protected `genie-qa-bootstrap` environment. Compute the digest locally from the
existing Default Gemini Project key without logging the key or digest. Keep the
existing approved digest, reference, tag and installed paid key in place.
Only the credential owner handles the candidate key itself.

From `oasisbaklawa2006`, dispatch **Genie QA Gemini rotation candidate preflight
(read-only)** on `main` with `release_sha` equal to the merged commit. The
independent reviewer approves the protected environment job. The workflow
requires the fresh unedited review, checks the candidate proof, and compares the
live held inventory, function versions, protected census and spent histories.
The comparison predicts a single version increment for each function. It does
not claim that the rotation has happened.

Review the immutable `genie-qa-gemini-rotation-preflight-<sha>-<run>` artifact.
Use its target inventory hash, tag and expected function metadata in the
separately reviewed source update and exact QA writer approval. A later read-only
check must verify the actual rotation before the WAV diagnostic or the newly
reviewed negative HTTP baseline can be used. Never reuse either spent smoke row.
