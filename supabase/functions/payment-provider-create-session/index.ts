import { handleQaPayment } from "../_shared/qaBuyerPayment.ts";

Deno.serve((request) => handleQaPayment(request, (name) => Deno.env.get(name), fetch));
