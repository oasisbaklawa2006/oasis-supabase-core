-- Live Easebuzz checkout (switched off until EASEBUZZ_ENABLED=true): one service-only entry point over the existing
-- provider-neutral gateway boundary. It records the provider event and, for a verified success, settles the intent into
-- order_payments as 'uploaded' (Finance verification stays separate). Nothing here calls a provider or holds a secret.

create or replace function public.apply_easebuzz_payment_result_v1(
  p_intent_id uuid,
  p_event_type text,
  p_provider_payment_id text,
  p_provider_amount numeric,
  p_payload jsonb
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, extensions
as $$
declare
  v_type text := lower(btrim(coalesce(p_event_type, '')));
  v_intent public.payment_gateway_payable_intents%rowtype;
  v_payload jsonb;
  v_event uuid;
  v_key text;
begin
  if auth.role() is distinct from 'service_role' then
    raise exception 'PAYMENT_GATEWAY_PROVIDER_EVENT_SERVICE_ONLY' using errcode = '42501';
  end if;
  if v_type not in ('order_created', 'payment_success', 'payment_failed') then
    raise exception 'PAYMENT_GATEWAY_PROVIDER_EVENT_EVIDENCE_REQUIRED' using errcode = 'P0001';
  end if;
  select * into v_intent from public.payment_gateway_payable_intents where id = p_intent_id for update;
  if not found then
    raise exception 'PAYMENT_GATEWAY_INTENT_NOT_FOUND' using errcode = 'P0001';
  end if;

  v_key := 'easebuzz:' || v_type || ':' || p_intent_id::text;
  v_payload := coalesce(p_payload, '{}'::jsonb);
  select e.provider_event_id into v_event
    from public.record_payment_gateway_provider_event_v1(
      p_intent_id, v_type, 'easebuzz:' || v_type, p_provider_payment_id, p_provider_amount, 'INR',
      v_payload, encode(extensions.digest(v_payload::text, 'sha256'), 'hex'), true,
      'easebuzz:' || p_intent_id::text, v_key,
      case when v_type = 'order_created' then p_intent_id::text end
    ) e;

  if v_type <> 'payment_success' then
    return jsonb_build_object('outcome', 'recorded');
  end if;

  -- The 30 minute intent window limits starting a payment, not receiving one. Money the provider confirms after it must
  -- still reach Finance (OA-FIN-PAY-002 rule 5), so the window is reopened for this settlement only.
  if v_intent.status <> 'success' and v_intent.expires_at <= statement_timestamp() then
    update public.payment_gateway_payable_intents
       set expires_at = statement_timestamp() + interval '1 minute',
           facts_snapshot = facts_snapshot || jsonb_build_object('late_success_original_expires_at', v_intent.expires_at)
     where id = p_intent_id;
  end if;

  -- A settlement refusal must not discard the provider evidence recorded above.
  begin
    perform public.settle_payment_gateway_intent_v1(
      p_intent_id, v_event, 'easebuzz:' || p_intent_id::text, 'easebuzz:settle:' || p_intent_id::text);
  exception when others then
    raise warning 'EASEBUZZ_SETTLEMENT_HELD intent % : %', p_intent_id, sqlerrm;
    return jsonb_build_object('outcome', 'recorded_unsettled', 'reason', sqlerrm);
  end;
  return jsonb_build_object('outcome', 'settled');
end;
$$;

revoke all on function public.apply_easebuzz_payment_result_v1(uuid, text, text, numeric, jsonb)
  from public, anon, authenticated;
grant execute on function public.apply_easebuzz_payment_result_v1(uuid, text, text, numeric, jsonb) to service_role;

comment on function public.apply_easebuzz_payment_result_v1(uuid, text, text, numeric, jsonb) is
  'Edge-only: records a signature-verified Easebuzz event and settles a success as uploaded proof for Finance.';

notify pgrst, 'reload schema';
