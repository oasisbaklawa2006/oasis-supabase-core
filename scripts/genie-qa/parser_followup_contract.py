"""One reviewed follow-up only. No credentials, I/O or runtime overrides."""
LEGACY_RUN = "602d0f91-66c8-412f-8518-3bd3edf47694"
LEGACY_SHA = "509b5a5bc53ba7179e55b6e989ffff6340462209f5fb0b6cdea349ac9d14d8bc"
FOLLOWUP_RUN = "c5c119ed-6986-4ce9-965d-a664a3a23c99"
AUTH = "AUTHORIZE-GENIE-QA-ONE-FOLLOWUP-SMOKE"
UPGRADE_AUTH = "AUTHORIZE-GENIE-QA-ONE-FOLLOWUP-AUTHORITY"
LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.followup_window w"""
HISTORY = """SELECT jsonb_build_object('count',count(*),
'run_id',min(run_id::text),'mask',min(reserved_mask),
'expired',bool_and(expires_at<clock_timestamp()),
'sha',min(encode(sha256(convert_to(to_jsonb(w)::text||chr(10),'UTF8')),'hex')))
FROM genie_qa_parser_budget.run_window w"""


def validate_history(value):
    # Called with read-only evidence only; there is no override to reset a row.
    from negative_http_transport import require
    require(value == {'count': 1, 'run_id': LEGACY_RUN, 'mask': 31,
                      'expired': True, 'sha': LEGACY_SHA}, 'QA_FOLLOWUP_HISTORY_DRIFT_OR_UNEXPIRED')
