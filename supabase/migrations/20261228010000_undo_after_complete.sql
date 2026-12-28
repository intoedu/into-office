-- ============================================================
-- 서명 되돌리기 범위 넓히기 — 제출(완료)한 뒤에도 서명자가 직접 고칠 수 있게
--
-- 전: 서명 후 30분 안 + 문서가 아직 완료되지 않았을 때만 → 마지막 서명자는 전혀 고칠 수 없었다
-- 후: · 완료 전  : 서명 기한 안이면 언제든
--     · 완료 후  : 완료된 지 24시간 안 (서명 기한도 남아 있어야 한다 — 지났으면 다시 서명할 수 없다)
--       완료를 풀고 진행 중으로 돌아가며, 고친 사람이 다시 서명해야 다시 완료된다. 다른 사람의 서명은 그대로.
-- 24시간이 지난 완료 문서는 요청자의 「재요청하기」(esign_rerequest)로 고친다.
-- 완료를 푼 경우 처음 완료된 시각을 signature_undos.doc_completed_at 에 남긴다.
-- ============================================================
alter table esign.signature_undos add column if not exists doc_completed_at timestamptz;
comment on column esign.signature_undos.doc_completed_at is '완료된 문서를 되돌린 경우, 그때까지의 완료 시각';
comment on table esign.signature_undos is '서명자가 되돌리거나 요청자가 재요청해 풀린 서명 기록';

create or replace function public.esign_undo_signature(p_token text)
returns jsonb language plpgsql security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare
  v_s   esign.signers%rowtype;
  v_doc esign.documents%rowtype;
  v_was_complete boolean;
begin
  select * into v_s from esign.signers where sign_token = p_token for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'INVALID_TOKEN'); end if;
  if v_s.status <> 'signed' then return jsonb_build_object('ok', false, 'error', 'NOT_SIGNED'); end if;

  select * into v_doc from esign.documents where id = v_s.document_id for update;
  if v_doc.status in ('cancelled', 'expired') or v_doc.deleted_at is not null then
    return jsonb_build_object('ok', false, 'error', 'DOC_CLOSED');
  end if;
  v_was_complete := v_doc.status = 'complete';
  if v_was_complete and coalesce(v_doc.completed_at, v_s.signed_at, '-infinity') < now() - interval '24 hours' then
    return jsonb_build_object('ok', false, 'error', 'UNDO_TIME_PASSED');
  end if;
  if v_doc.deadline is not null and v_doc.deadline < now() then
    return jsonb_build_object('ok', false, 'error', 'DEADLINE_PASSED');
  end if;

  insert into esign.signature_undos (document_id, signer_id, signed_at, sig_method, doc_completed_at)
  values (v_s.document_id, v_s.id, v_s.signed_at, v_s.sig_method,
          case when v_was_complete then v_doc.completed_at end);

  update esign.signers
     set status = 'viewed', sig_method = null, sig_data = null,
         consent_agreed = false, consent_at = null, signed_at = null
   where id = v_s.id;

  update esign.fields set filled = false where signer_id = v_s.id;

  update esign.documents d
     set status = case when exists (select 1 from esign.signers s where s.document_id = d.id and s.status = 'signed')
                       then 'progress' else 'waiting' end,
         completed_at = null,
         signed_file_path = null
   where d.id = v_doc.id;

  return jsonb_build_object('ok', true, 'was_complete', v_was_complete);
end $$;

revoke all on function public.esign_undo_signature(text) from public;
grant execute on function public.esign_undo_signature(text) to anon, authenticated, service_role;
