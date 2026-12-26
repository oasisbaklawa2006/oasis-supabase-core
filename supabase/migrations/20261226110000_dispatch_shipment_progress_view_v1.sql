-- Shipment progress on the dispatch execution view.
--
-- b2b_dispatch_consignments.status is written once, as 'draft', and nothing advances it. The view also read Finance's
-- answer only from b2b_dispatch_releases, which the governed Finance exit does not write. So a shipment that was
-- packed, invoiced, cleared and out of the gate still read "draft / HOLD / 0 dispatched" on every dispatch screen.
--
-- This derives those three columns from the records that are written: cartons, packing-list versions, Finance's
-- packing-list receipt and its DISPATCH clearance. A status stored on the consignment still wins. Column names, order
-- and types are unchanged, the view stays security_invoker, and no row is written. It authorises nothing: the gate and
-- ready-to-load functions keep making their own checks.

BEGIN;

CREATE OR REPLACE VIEW public.b2b_dispatch_shipment_execution_view
WITH (security_invoker = true) AS
 SELECT c.id AS consignment_id,
    c.consignment_number,
    c.order_id,
    o.order_number,
        CASE
            WHEN c.status <> 'draft'::text THEN c.status
            WHEN carton.carton_count > 0 AND carton.gone_count = carton.carton_count THEN 'dispatched'::text
            WHEN carton.gone_count > 0 THEN 'loaded'::text
            WHEN carton.carton_count > 0 AND carton.ready_count = carton.carton_count THEN 'ready_to_load'::text
            WHEN clearance.dispatch_cleared THEN 'commercially_released'::text
            WHEN packing_list.status = 'submitted_to_finance'::text THEN 'finance_check'::text
            WHEN packing_list.status IS NOT NULL THEN 'packing_list_generated'::text
            WHEN carton.carton_count > 0 THEN 'under_cartonisation'::text
            WHEN COALESCE(line.accepted_qty, (0)::numeric) > (0)::numeric THEN 'receiving'::text
            ELSE c.status
        END AS consignment_status,
    c.dispatch_mode,
    c.committed_cutoff,
    c.planned_departure_at,
    c.actual_departure_at,
    NULLIF(btrim((c.destination_snapshot ->> 'consignee_name'::text)), ''::text) AS consignee_name,
    NULLIF(btrim((c.destination_snapshot ->> 'address_line1'::text)), ''::text) AS ship_to_address_line1,
    NULLIF(btrim((c.destination_snapshot ->> 'address_line2'::text)), ''::text) AS ship_to_address_line2,
    NULLIF(btrim((c.destination_snapshot ->> 'city'::text)), ''::text) AS destination_city,
    NULLIF(btrim((c.destination_snapshot ->> 'state'::text)), ''::text) AS destination_state,
    NULLIF(btrim((c.destination_snapshot ->> 'pincode'::text)), ''::text) AS destination_pincode,
    NULLIF(btrim((c.destination_snapshot ->> 'delivery_contact_name'::text)), ''::text) AS delivery_contact_name,
    NULLIF(btrim((c.destination_snapshot ->> 'delivery_contact_phone'::text)), ''::text) AS delivery_contact_phone,
    NULLIF(btrim((c.handling_instructions ->> 'delivery_instructions'::text)), ''::text) AS delivery_instructions,
    COALESCE(carton.carton_count, (0)::bigint) AS carton_count,
    COALESCE(line.selected_qty, (0)::numeric) AS selected_qty,
    COALESCE(line.packed_qty, (0)::numeric) AS packed_qty,
    GREATEST(COALESCE(line.dispatched_qty, (0)::numeric), COALESCE(gone.quantity, (0)::numeric)) AS dispatched_qty,
    shipment.transporter_name,
    shipment.vehicle_number,
    shipment.tracking_lr_awb,
    shipment.delivery_state,
    release.pi_reference AS invoice_pi_reference,
    release.invoice_reference,
    o.eway_bill_number,
    o.eway_bill_url,
        CASE
            WHEN clearance.dispatch_cleared THEN 'CLEARED'::text
            WHEN (release.release_state = ANY (ARRAY['commercially_clear'::text, 'approved_credit_dispatch'::text, 'cod_collection_instruction'::text, 'exception_approved'::text])) THEN 'CLEARED'::text
            ELSE 'HOLD'::text
        END AS finance_status,
    COALESCE(exception.open_exception_count, (0)::bigint) AS open_exception_count
   FROM (((((((((public.b2b_dispatch_consignments c
     JOIN public.orders o ON ((o.id = c.order_id)))
     LEFT JOIN LATERAL ( SELECT count(*) AS carton_count,
            count(*) FILTER (WHERE bc.status = 'handed_over'::text) AS gone_count,
            count(*) FILTER (WHERE bc.status = ANY (ARRAY['ready_to_load'::text, 'loaded'::text, 'handed_over'::text])) AS ready_count
           FROM public.b2b_dispatch_cartons bc
          WHERE (bc.consignment_id = c.id)) carton ON (true))
     LEFT JOIN LATERAL ( SELECT sum(cl.selected_qty) AS selected_qty,
            sum(cl.packed_qty) AS packed_qty,
            sum(cl.dispatched_qty) AS dispatched_qty,
            sum(cl.accepted_ready_qty) AS accepted_qty
           FROM public.b2b_dispatch_consignment_lines cl
          WHERE (cl.consignment_id = c.id)) line ON (true))
     LEFT JOIN LATERAL ( SELECT r.release_state,
            r.pi_reference,
            r.invoice_reference
           FROM public.b2b_dispatch_releases r
          WHERE (r.consignment_id = c.id)
          ORDER BY r.created_at DESC
         LIMIT 1) release ON (true))
     LEFT JOIN public.b2b_dispatch_shipments shipment ON ((shipment.consignment_id = c.id)))
     LEFT JOIN LATERAL ( SELECT count(*) AS open_exception_count
           FROM public.b2b_dispatch_exceptions be
          WHERE ((be.consignment_id = c.id) AND (be.status <> ALL (ARRAY['resolved'::text, 'voided'::text])))) exception ON (true))
     LEFT JOIN LATERAL ( SELECT sum(ci.quantity) AS quantity
           FROM public.b2b_dispatch_carton_items ci
             JOIN public.b2b_dispatch_cartons gc ON gc.id = ci.carton_id
          WHERE gc.consignment_id = c.id AND gc.status = 'handed_over'::text) gone ON (true))
     LEFT JOIN LATERAL ( SELECT pl.status
           FROM public.b2b_dispatch_packing_list_versions pl
          WHERE pl.consignment_id = c.id AND pl.status <> 'superseded'::text
          ORDER BY pl.version_number DESC
         LIMIT 1) packing_list ON (true))
     -- Clearance is given per order; it covers a shipment only when Finance's packing-list receipt includes its cartons.
     LEFT JOIN LATERAL ( SELECT true AS dispatch_cleared
           FROM public.finance_dispatch_clearance_authority_v1 a
             JOIN public.finance_dpl_receipts fr ON fr.order_id = a.order_id
             JOIN public.b2b_dispatch_cartons cc ON cc.consignment_id = c.id AND (fr.dpl_snapshot -> 'carton_ids') ? cc.id::text
          WHERE a.order_id = c.order_id AND a.dispatch_cleared
         LIMIT 1) clearance ON (true));

REVOKE ALL ON TABLE public.b2b_dispatch_shipment_execution_view FROM anon;
GRANT SELECT ON TABLE public.b2b_dispatch_shipment_execution_view TO authenticated;

COMMIT;
