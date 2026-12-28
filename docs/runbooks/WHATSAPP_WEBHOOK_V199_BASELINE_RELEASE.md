# whatsapp-webhook release from the v199 baseline

Live baseline: function version 199 or later with bundle
`d3b7f7e583548b49f58c21eb612937c3fad65abe42ebc03317fe25969f0f98bb`, released from `2e2048f` on
28 December 2026 IST (run 52207270788). The version is a floor; the bundle hash identifies the code.

Candidate on top of that baseline: the webhook keeps the caption sent with a photo, video or document
(#781). No migration or secret change is needed. Captions already dropped are not restored.

Release: `.github/workflows/whatsapp-webhook-production-release.yml`, from protected `main`, with the
owner's approval. Rollback: `.github/workflows/whatsapp-webhook-production-rollback-v199.yml` restores
only the source captured by that forward run. After release, send one photo with a caption as a test
message and check the text appears in Central.
