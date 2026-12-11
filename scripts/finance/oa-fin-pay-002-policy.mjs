// OA-FIN-PAY-002 provider-neutral executable policy kernel.
// Pure calculations, NOT authorization or a financial ledger. Inputs must come from locked canonical facts;
// transactional receipt identity, RLS, audit, reservations and mutations belong in governed Core RPCs.
// INR minor units only, no floating point money or live provider calls.
function money(value, field) {
  if (!Number.isSafeInteger(value) || value < 0) throw new RangeError(`Invalid ${field}`);
  return BigInt(value);
}

function safe(value) {
  if (value < 0n || value > BigInt(Number.MAX_SAFE_INTEGER)) throw new RangeError("Minor unit overflow");
  return Number(value);
}

function id(value, field) {
  if (typeof value !== "string" || !value.trim() || value.trim() !== value) throw new TypeError(`Invalid ${field}`);
  return value;
}

function timestamp(value, field) {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/.test(value)) throw new TypeError(`Invalid ${field}`);
  const ms = Date.parse(value);
  if (!Number.isFinite(ms) || new Date(ms).toISOString() !== value) throw new TypeError(`Invalid ${field}`);
  return ms;
}

export function advanceFacts(orderMinor, tier) {
  const order = money(orderMinor, "order");
  let required;
  switch (tier) {
    case "zero": required = 0n; break;
    case "general": required = ((order * 3n + 499999n) / 500000n) * 50000n; break;
    case "priority": required = order; break;
    default: throw new TypeError("Invalid advance tier");
  }
  return { requiredMinor: safe(required), policyExceptionRequired: required > order };
}

export function transferWindow(acceptedAt, now) {
  const start = timestamp(acceptedAt, "acceptedAt");
  const check = timestamp(now, "now");
  if (check < start) throw new RangeError("Acceptance in future");
  const end = start + 86_400_000;
  return { expiresAt: new Date(end).toISOString(), state: check < end ? "open" : "refresh_required" };
}

export function receiptVariance(receivedMinor, payableMinor) {
  const received = money(receivedMinor, "received");
  const payable = money(payableMinor, "payable");
  const applied = received < payable ? received : payable;
  return { appliedMinor: safe(applied), remainingMinor: safe(payable - applied), walletMinor: safe(received - applied), autoRefundMinor: 0 };
}

export function planReceiptAllocation(companyId, receivedMinor, invoices, selectedIds) {
  id(companyId, "company");
  let remaining = money(receivedMinor, "received");
  if (remaining === 0n || !Array.isArray(invoices) || !Array.isArray(selectedIds)) throw new TypeError("Invalid receipt allocation input");
  const byId = new Map();
  for (const invoice of invoices) {
    const key = id(invoice.id, "invoice");
    if (byId.has(key) || invoice.companyId !== companyId || typeof invoice.eligible !== "boolean") throw new Error("Invalid invoice scope");
    byId.set(key, { key, due: timestamp(invoice.dueAt, "dueAt"), issued: timestamp(invoice.issuedAt, "issuedAt"), amount: money(invoice.outstandingMinor, "outstanding"), eligible: invoice.eligible });
  }
  const selected = new Set();
  for (const key of selectedIds) {
    const invoice = byId.get(key);
    if (!invoice || !invoice.eligible || invoice.amount === 0n || selected.has(key)) throw new Error("Invalid selected invoice");
    selected.add(key);
  }
  const fifo = [...byId.values()].filter(x => x.eligible && x.amount > 0n && !selected.has(x.key)).sort((a,b) => a.due-b.due || a.issued-b.issued || (a.key < b.key ? -1 : a.key > b.key ? 1 : 0));
  const allocations = [];
  for (const invoice of [...selectedIds.map(key => byId.get(key)), ...fifo]) {
    if (remaining === 0n) break;
    const applied = remaining < invoice.amount ? remaining : invoice.amount;
    allocations.push({ invoiceId: invoice.key, amountMinor: safe(applied), source: selected.has(invoice.key) ? "customer" : "fifo" });
    remaining -= applied;
  }
  return { allocations, walletMinor: safe(remaining), autoRefundMinor: 0 };
}

export function cashEligibility(proposedMinor, dailyMinor, transactionMinor, eventMinor, factsComplete) {
  const proposed = money(proposedMinor, "proposed");
  const prior = [money(dailyMinor, "daily"),money(transactionMinor, "transaction"),money(eventMinor, "event")];
  const aggregate = prior.map(x => safe(x+proposed));
  return { eligible: factsComplete === true && proposed > 0n && aggregate.every(x => x < 20_000_000), aggregateMinor: aggregate };
}

export function creditEligibility(input) {
  const limit = money(input.limitMinor, "limit");
  const utilized = money(input.utilizedMinor, "utilized");
  const reserved = money(input.reservedMinor, "reserved");
  const requested = money(input.requestedMinor, "requested");
  const overdue = money(input.overdueMinor, "overdue");
  const available = limit > utilized+reserved ? limit-utilized-reserved : 0n;
  const now = timestamp(input.now, "now");
  const validUntil = timestamp(input.policyExpiresAt, "policyExpiresAt");
  const dueAt = timestamp(input.requestedDueAt, "requestedDueAt");
  const tenure = input.tenureDays;
  const validTenure = Number.isSafeInteger(tenure) && tenure > 0 && tenure <= 3660 && dueAt > now && dueAt-now <= tenure*86_400_000;
  return { availableMinor: safe(available), eligible: input.factsComplete === true && input.companyActive === true && input.policyActive === true && input.blockingHold === false && overdue === 0n && requested > 0n && requested <= available && validUntil > now && validTenure };
}

export function nextInstrumentState(current, next, evidence) {
  const edges = new Map([
    ["declared", ["handed_over","deposited"]],
    ["handed_over", ["deposited"]],
    ["deposited", ["awaiting_clearance"]],
    ["awaiting_clearance", ["cleared","dishonoured","returned"]],
    ["cleared", ["dishonoured","returned"]],
    ["dishonoured", []],
    ["returned", []],
  ]);
  const allowed = edges.get(current);
  if (!allowed || !allowed.includes(next)) throw new Error("Invalid instrument transition");
  id(evidence.evidenceRef, "evidence");
  if (next === "handed_over") id(evidence.collectingStaffId, "collecting staff");
  if (next === "cleared" && (evidence.bankMatched !== true || evidence.financeVerified !== true)) throw new Error("Realization unverified");
  if (["dishonoured","returned"].includes(next) && (evidence.bankMatched !== true || evidence.financeVerified !== true)) throw new Error("Return unverified");
  return { state: next, requiresReversal: current === "cleared" && ["dishonoured","returned"].includes(next), requiresHold: ["dishonoured","returned"].includes(next) };
}

export function nextWithdrawalState(current, next, evidence) {
  const edges = new Map([
    ["requested", ["reserved","rejected"]],
    ["reserved", ["approved","rejected"]],
    ["approved", ["payout_pending","rejected"]],
    ["payout_pending", ["paid","payout_failed"]],
    ["paid", []],
    ["rejected", []],
    ["payout_failed", []],
  ]);
  const allowed = edges.get(current);
  if (!allowed || !allowed.includes(next)) throw new Error("Invalid withdrawal transition");
  id(evidence.evidenceRef, "evidence");
  if (next === "reserved" && evidence.atomicReservation !== true) throw new Error("Wallet reservation required");
  if (next === "approved" && (evidence.financeApproved !== true || evidence.independentApproval !== true)) throw new Error("Governed approval required");
  if (next === "payout_pending" && evidence.verifiedDestination !== true) throw new Error("Verified bank destination required");
  if (["paid","payout_failed"].includes(next) && evidence.bankOutcomeVerified !== true) throw new Error("Bank payout outcome unverified");
  return { state: next, releaseReservation: (next === "rejected" && current !== "requested") || next === "payout_failed", settleReservation: next === "paid" };
}
