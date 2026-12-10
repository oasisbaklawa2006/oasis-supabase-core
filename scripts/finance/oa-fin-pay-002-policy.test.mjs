import { test } from "node:test";
import assert from "node:assert/strict";
import { advanceFacts, transferWindow, receiptVariance, planReceiptAllocation, cashEligibility, creditEligibility, nextInstrumentState, nextWithdrawalState } from "./oa-fin-pay-002-policy.mjs";

function runVectors(assert) {
  const eq=(a,b)=>assert(JSON.stringify(a)===JSON.stringify(b),`expected ${JSON.stringify(b)} got ${JSON.stringify(a)}`);
  const throws=(fn)=>{let denied=false;try{fn()}catch{denied=true}assert(denied,"expected denial")};
  eq(advanceFacts(900000,"general"),{requiredMinor:300000,policyExceptionRequired:false});
  eq(advanceFacts(1100000,"general"),{requiredMinor:350000,policyExceptionRequired:false});
  eq(advanceFacts(10000,"general"),{requiredMinor:50000,policyExceptionRequired:true});
  eq(advanceFacts(500001,"zero").requiredMinor,0);
  eq(advanceFacts(500001,"priority").requiredMinor,500001);
  throws(()=>advanceFacts(10.1,"general"));
  const accepted="2026-12-10T10:00:00.000Z", expiry="2026-12-11T10:00:00.000Z";
  eq(transferWindow(accepted,"2026-12-11T09:59:59.999Z"),{expiresAt:expiry,state:"open"});
  eq(transferWindow(accepted,expiry).state,"refresh_required");
  throws(()=>transferWindow("2026-02-30T00:00:00.000Z",expiry));
  eq(receiptVariance(90,100),{appliedMinor:90,remainingMinor:10,walletMinor:0,autoRefundMinor:0});
  eq(receiptVariance(110,100),{appliedMinor:100,remainingMinor:0,walletMinor:10,autoRefundMinor:0});
  eq(receiptVariance(100,100),{appliedMinor:100,remainingMinor:0,walletMinor:0,autoRefundMinor:0});
  const invoices=[{id:"old",companyId:"c",dueAt:accepted,issuedAt:accepted,outstandingMinor:60,eligible:true},{id:"new",companyId:"c",dueAt:expiry,issuedAt:accepted,outstandingMinor:50,eligible:true}];
  eq(planReceiptAllocation("c",130,invoices,["new"]),{allocations:[{invoiceId:"new",amountMinor:50,source:"customer"},{invoiceId:"old",amountMinor:60,source:"fifo"}],walletMinor:20,autoRefundMinor:0});
  throws(()=>planReceiptAllocation("c",130,[{...invoices[0],companyId:"foreign"}],[]));
  throws(()=>planReceiptAllocation("c",130,invoices,["old","old"]));
  eq(cashEligibility(1,19999998,0,0,true).eligible,true);
  eq(cashEligibility(1,19999999,0,0,true).eligible,false);
  eq(cashEligibility(1,0,19999999,0,true).eligible,false);
  eq(cashEligibility(1,0,0,19999999,true).eligible,false);
  eq(cashEligibility(1,0,0,0,false).eligible,false);
  const credit={limitMinor:1000,utilizedMinor:500,reservedMinor:200,requestedMinor:300,overdueMinor:0,now:accepted,policyExpiresAt:expiry,requestedDueAt:expiry,tenureDays:1,factsComplete:true,companyActive:true,policyActive:true,blockingHold:false};
  eq(creditEligibility(credit),{availableMinor:300,eligible:true});
  for(const patch of [{requestedMinor:301},{overdueMinor:1},{blockingHold:true},{policyExpiresAt:accepted},{factsComplete:false},{requestedDueAt:"2026-12-12T10:00:00.000Z"}])eq(creditEligibility({...credit,...patch}).eligible,false);
  throws(()=>nextInstrumentState("awaiting_clearance","cleared",{evidenceRef:"proof",bankMatched:true}));
  eq(nextInstrumentState("cleared","dishonoured",{evidenceRef:"proof",bankMatched:true,financeVerified:true}),{state:"dishonoured",requiresReversal:true,requiresHold:true});
  throws(()=>nextInstrumentState("declared","cleared",{evidenceRef:"proof",bankMatched:true,financeVerified:true}));
  throws(()=>nextWithdrawalState("requested","paid",{evidenceRef:"proof",bankOutcomeVerified:true}));
  throws(()=>nextWithdrawalState("reserved","approved",{evidenceRef:"proof",financeApproved:true}));
  eq(nextWithdrawalState("payout_pending","paid",{evidenceRef:"proof",bankOutcomeVerified:true}),{state:"paid",releaseReservation:false,settleReservation:true});
  eq(nextWithdrawalState("payout_pending","payout_failed",{evidenceRef:"proof",bankOutcomeVerified:true}),{state:"payout_failed",releaseReservation:true,settleReservation:false});
}

test("OA-FIN-PAY-002 policy vectors", () => runVectors((condition, message) => assert.ok(condition, message)));

test("transition graphs reject inherited-property and non-string keys", () => {
  const evidence = { evidenceRef: "proof", bankMatched: true, financeVerified: true, bankOutcomeVerified: true };
  for (const key of ["__proto__", "constructor", "prototype", "toString", "hasOwnProperty", null, {}, ["declared"]]) {
    assert.throws(() => nextInstrumentState(key, "deposited", evidence), /Invalid instrument transition/);
    assert.throws(() => nextWithdrawalState(key, "paid", evidence), /Invalid withdrawal transition/);
  }
  assert.deepEqual(nextInstrumentState("declared", "deposited", evidence), {state:"deposited",requiresReversal:false,requiresHold:false});
});
