-- Disable the legacy manual late-fee assessment entry points.
-- Late fees are reconciled automatically during get_student_money_ledger reads.
-- There must be no manual assessment button or RPC path.

-- Function: public.assess_late_fees
CREATE OR REPLACE FUNCTION public.assess_late_fees(p_as_of_date date DEFAULT CURRENT_DATE)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Manual late-fee assessment is disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;

-- Function: public.assess_student_late_fee
CREATE OR REPLACE FUNCTION public.assess_student_late_fee(p_student_id uuid, p_parent_obligation_id uuid, p_as_of_date date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Manual late-fee assessment is disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;

-- Function: public.preview_late_fee_assessment
CREATE OR REPLACE FUNCTION public.preview_late_fee_assessment(p_as_of_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Late-fee previews are disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;
