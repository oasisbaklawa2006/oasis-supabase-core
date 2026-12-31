-- Order line completion counts in the order's unit (20261231190000): buyer order to completed line.
begin;
create extension if not exists pgtap with schema extensions;
select plan(4);

set local session_replication_role = replica;
insert into auth.users(id,email) select ('c0000000-0000-4000-8000-00000000000'||n)::uuid, 'chain'||n||'@test.invalid' from generate_series(1,7) n;
insert into public.users(id,role,name,is_active) values
 ('c0000000-0000-4000-8000-000000000002','FINANCE_HEAD','fin',true),('c0000000-0000-4000-8000-000000000003','ADMIN','adm',true),
 ('c0000000-0000-4000-8000-000000000004','PRODUCTION_HEAD','prod',true),('c0000000-0000-4000-8000-000000000005','PACKING_SUPERVISOR','pack',true),
 ('c0000000-0000-4000-8000-000000000006','DISPATCH_MANAGER','disp',true),('c0000000-0000-4000-8000-000000000007','SECURITY_CONTROL','gate',true);
insert into public.companies(id,business_name,status,is_frozen,discount_percentage,registered_address) values ('c0000000-0000-4000-8000-0000000000a1','Chain Co','active',false,0,'Delhi');
insert into public.profiles(id,company_id,is_approved,status,role) values ('c0000000-0000-4000-8000-000000000001','c0000000-0000-4000-8000-0000000000a1',true,'approved','b2b_buyer');
insert into public.profiles(id,is_approved,status,role) select id,true,'approved',role from public.users where id::text like 'c0000000-0000-4000-8000-00000000000%';
insert into public.user_role_map(user_id,role_id) select u.id,r.id from public.users u join public.roles r on lower(r.role_key)=lower(u.role) where u.id::text like 'c0000000%';
insert into public.products(id,name,product_name,category,sku,hsn_code,is_active,visible_in_catalog,is_catalogue_ready,usage_scope,uom,moq,net_weight_grams,production_department,kg_per_primary_pack)
 values ('c0000000-0000-4000-8000-0000000000b1','Chain Baklawa','Chain Baklawa','bulk_sweets','OAS-CHAIN-1','21069099',true,true,true,'sellable','kg',1,1000,(select 'arabic_sweets'),0.5);
insert into public.product_pricing_rules(product_id,base_price,currency,uom,gst_rate,tax_inclusive,price_channel,approval_status) values ('c0000000-0000-4000-8000-0000000000b1',750,'INR','kg',5,false,'b2b','approved');
set local session_replication_role = origin;
create temp table ctx(k text primary key, v text); grant all on ctx to authenticated;
create function pg_temp.act(n int) returns void language sql as $$ select set_config('request.jwt.claims', json_build_object('sub','c0000000-0000-4000-8000-00000000000'||n,'role','authenticated','aal','aal2')::text, true), set_config('request.jwt.claim.sub','c0000000-0000-4000-8000-00000000000'||n, true); $$;
grant execute on all functions in schema pg_temp to authenticated;
set local role authenticated; select pg_temp.act(1);
select * from public.add_customer_order_draft_line_v1('c0000000-0000-4000-8000-0000000000b1',10);
insert into ctx select 'quote', public.customer_checkout_quote_v1()::text;
select v from ctx where k='quote';
insert into ctx select 'order', order_id::text from public.submit_customer_order_quoted_v1('chain-1', (select v::jsonb->>'fingerprint' from ctx where k='quote'), null);
reset role;
select order_number,status,sales_order_value,advance_required from public.orders where id=(select v::uuid from ctx where k='order');
select 'versions', count(*) from public.sales_order_commercial_versions where order_id=(select v::uuid from ctx where k='order');
insert into ctx select 'ver', id::text from public.sales_order_commercial_versions where order_id=(select v::uuid from ctx where k='order');
set local role authenticated; select pg_temp.act(2);
insert into ctx select 'pi', pi_id::text from public.create_sales_order_proforma_invoice_v1((select v::uuid from ctx where k='order'),(select v::uuid from ctx where k='ver'),'Proforma for order','CENTRAL_FINANCE','c1','c1');
select status, customer_visible_pi_number from public.issue_sales_order_proforma_invoice_v1((select v::uuid from ctx where k='pi'),'Issued to customer','CENTRAL_FINANCE','c2','c2');
insert into ctx select 'payraw', to_jsonb(r)::text from public.record_order_payment_proof_v1((select v::uuid from ctx where k='order'),(select v::uuid from ctx where k='pi'),(select v::uuid from ctx where k='ver'),'advance',2500,'INR','BANK_TRANSFER','UTR-CHAIN-1','Chain Co','proof/chain','CENTRAL','chain-ref','c3','c3') r;
select v from ctx where k='payraw';
select public.verify_order_payment_v1((select coalesce(v::jsonb->>'payment_id', v::jsonb->'record_order_payment_proof_v1'->>'payment_id')::uuid from ctx where k='payraw'),2500,'UTR-CHAIN-1','bank/statement','Verified in bank','c4','c4');
select public.update_order_finance_verification_v1((select v::uuid from ctx where k='order'),'verified_advance');
select public.get_finance_operations_clearance_facts_v1((select v::uuid from ctx where k='order'),(select v::uuid from ctx where k='pi'),(select v::uuid from ctx where k='ver'));
select * from public.decide_finance_operations_clearance_v1((select v::uuid from ctx where k='order'),(select v::uuid from ctx where k='pi'),(select v::uuid from ctx where k='ver'),'GRANTED','Finance review approved','core-finance-facts:x','CENTRAL','ops:1','c5','c5');
select public.release_order_to_in_production_v1((select v::uuid from ctx where k='order'));
reset role;
select 'order_status', status from public.orders where id=(select v::uuid from ctx where k='order');
select 'item', production_status, department, task_type from public.order_items where order_id=(select v::uuid from ctx where k='order');
insert into ctx select 'item', id::text from public.order_items where order_id=(select v::uuid from ctx where k='order');
set local role authenticated; select pg_temp.act(3);
insert into ctx select 'res', (r).id::text from (select public.reserve_rgs_stock('RGS-ORDER-LINE-'||(select v from ctx where k='item'),(select v::uuid from ctx where k='order'),'c0000000-0000-4000-8000-0000000000b1','OAS-CHAIN-1',10,'B2B','rgs-order-line:'||(select v from ctx where k='item'),'normal','FINISHED_GOODS',null,null,'b2b','order_item:'||(select v from ctx where k='item')) r) x;
select (public.create_production_shortage_demand((select v::uuid from ctx where k='res'),'arabic_sweets','normal','c6')).*;
reset role;
insert into ctx select 'job', id::text from public.production_jobs where order_id=(select v::uuid from ctx where k='order') limit 1;
select 'job', department, order_item_id is not null, assigned_qty, status from public.production_jobs where id=(select v::uuid from ctx where k='job');
set local role authenticated; select pg_temp.act(3);
select status, stage from public.accept_production_job((select v::uuid from ctx where k='job'),'B-CHAIN-1','c7');
select status, stage from public.start_production_job((select v::uuid from ctx where k='job'),'c8');
select public.record_production_output((select v::uuid from ctx where k='job'),10,0,'B-CHAIN-1','c9');
select status, stage from public.advance_production_job_stage((select v::uuid from ctx where k='job'),'c9a');
select status, stage from public.advance_production_job_stage((select v::uuid from ctx where k='job'),'c9b');
select status, stage, locked from public.declare_production_ready((select v::uuid from ctx where k='job'),'c9c');
set local role authenticated; select pg_temp.act(3);
insert into ctx select 'tra', (r).id::text from (select public.dispatch_production_to_rgs((select v::uuid from ctx where k='job'),5,'c10a') r) x;
select public.record_rgs_receipt((select v::uuid from ctx where k='tra'),10,'c11a');
select public.accept_rgs_production_receipt((select v::uuid from ctx where k='tra'),10,0,0,0,'c12a');
select is((select public.complete_order_item_from_production_v1((select v::uuid from ctx where k='item'),'c13a')->>'outcome'),'PARTIAL','5 kg of a 10 kg line is not complete');
reset role;
select is((select actual_packed_qty from public.order_items where id=(select v::uuid from ctx where k='item')),5,'packed quantity is in the order unit');
-- The remaining ten packs arrive (test fixture writes the accepted total directly).
set local session_replication_role = replica;
update public.production_rgs_transfers set declared_qty=20, received_qty=20, accepted_qty=20 where id=(select v::uuid from ctx where k='tra');
set local session_replication_role = origin;
set local role authenticated; select pg_temp.act(3);
select is((select public.complete_order_item_from_production_v1((select v::uuid from ctx where k='item'),'c13b')->>'outcome'),'COMPLETE','the full 10 kg completes the line');
reset role;
select is((select actual_packed_qty from public.order_items where id=(select v::uuid from ctx where k='item')),10,'all ten units are recorded');
select * from finish();
rollback;
