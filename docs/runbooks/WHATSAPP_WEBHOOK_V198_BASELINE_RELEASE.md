# whatsapp-webhook release from the v198 baseline

Live baseline: function version 198 or later with bundle
`874ee1017c0553060dc8066fa21dd4cf6eb3436d35b584f48f3c7ee8ff8b504b`, released from `bcb785a` on
24 December 2026 IST (run 51454122946). The version is a floor; the bundle hash identifies the code.

Candidate on top of that baseline: inbound media fetched through Click2API by media id (#773) and the
webhook media download routed only through the governed fetch (#774). The function needs the existing
`CLICK2API_ACCESS_TOKEN` secret. The media-by-id address has not been tried against a live message.

Release: `.github/workflows/whatsapp-webhook-production-release.yml`, from protected `main`, with the
owner's approval. Rollback: `.github/workflows/whatsapp-webhook-production-rollback-v198.yml` restores
only the source captured by that forward run. After release, send one image, one PDF and one voice note
as test messages.
