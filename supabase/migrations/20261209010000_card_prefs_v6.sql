-- ============================================================
-- 서명자 화면 「작성할 항목」 목록에 보일 칸 (서버 기능 버전 6)
--   · 요청자가 칸마다 목록에 보일지 정한다 (input_fields.in_card · 기본 true)
--   · 「서명할 곳」 줄도 서명자마다 보일지 정한다 (signers.card_sig · 기본 true)
--   · 화면 표시만 바꾼다. 목록에서 뺀 칸도 문서에 그대로 있고, 필수 여부 · 서명 전 확인(트리거)은 그대로다
--     서명자는 문서의 칸을 눌러 채운다
--
-- 이미 보낸 문서 · 이 값을 보내지 않는 화면은 지금과 똑같이(모두 보이기) 동작한다.
-- 화면은 esign_inputs_ready 의 version 이 6 이상일 때만 이 값을 보내므로,
-- 이 파일을 적용하기 전에도 화면 배포는 안전하다.
-- 여러 번 실행해도 같은 결과가 되도록 작성했다.
-- ============================================================

alter table esign.input_fields add column if not exists in_card boolean not null default true;
comment on column esign.input_fields.in_card is
  '서명자 화면 「작성할 항목」 목록에 보일지 — false 면 문서의 칸으로만 채운다 (필수 여부는 required 그대로)';
alter table esign.signers add column if not exists card_sig boolean not null default true;
comment on column esign.signers.card_sig is
  '서명자 화면 「작성할 항목」 목록에 「서명할 곳」 줄을 보일지 (서명은 늘 필수)';

-- ---------- 화면의 기능 확인 — version 6 부터 「작성할 항목」 표시 설정 ----------
create or replace function public.esign_inputs_ready()
returns jsonb language sql stable
as $$ select jsonb_build_object('ok', true, 'version', 6, 'marks', true, 'mark_areas', true, 'input_kinds', true, 'choice_must', true, 'card_prefs', true); $$;
grant execute on function public.esign_inputs_ready() to anon, authenticated, service_role;

-- ---------- 요청자: 기입 항목 저장 (문서 만든 직후 1회) ----------
-- p_fields: [{ sign_token, kind, label, purpose, mode, required, max_len, page, x, y, w, h,
--              options?: [{ label, x, y, w, h, must? }], multi?, in_card? }]   — options · multi 는 선택형(choice)만
-- v5 와 같고, in_card(서명자 화면 「작성할 항목」 목록에 보일지 · 없으면 true)를 저장한다
create or replace function public.esign_set_doc_inputs(p_document_id uuid, p_fields jsonb)
returns jsonb language plpgsql security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare
  v_doc   esign.documents%rowtype;
  v_f     jsonb;
  v_sid   uuid;
  v_kind  text; v_mode text; v_label text;
  v_opts  jsonb; v_multi boolean; v_req boolean; v_must int;
  v_i     int := 0;
begin
  if not esign.can_manage_doc(p_document_id) then
    return jsonb_build_object('ok', false, 'error', 'FORBIDDEN');
  end if;
  select * into v_doc from esign.documents where id = p_document_id;
  if v_doc.status in ('complete','cancelled','expired') then
    return jsonb_build_object('ok', false, 'error', 'DOC_CLOSED');
  end if;
  if exists (select 1 from esign.signers where document_id = p_document_id and status = 'signed') then
    return jsonb_build_object('ok', false, 'error', 'ALREADY_SIGNED');
  end if;
  if exists (select 1 from esign.input_fields where document_id = p_document_id) then
    return jsonb_build_object('ok', false, 'error', 'ALREADY_SET');
  end if;
  if jsonb_typeof(p_fields) <> 'array' or jsonb_array_length(p_fields) > 60 then
    return jsonb_build_object('ok', false, 'error', 'BAD_FIELDS');
  end if;

  for v_f in select * from jsonb_array_elements(p_fields) loop
    select s.id into v_sid from esign.signers s
     where s.document_id = p_document_id and s.sign_token = v_f->>'sign_token';
    if v_sid is null then
      raise exception 'SIGNER_NOT_IN_DOC';
    end if;
    v_kind  := coalesce(v_f->>'kind', 'custom');
    v_mode  := case v_kind
                 when 'phone' then 'phone' when 'email' then 'email' when 'date' then 'date'
                 when 'number' then 'digits' when 'name' then 'letters'
                 when 'address' then 'mixed' when 'text' then 'mixed'
                 when 'birth' then 'birth' when 'bizno' then 'bizno' when 'account' then 'account'
                 when 'url' then 'url' when 'choice' then 'choice'
                 else coalesce(nullif(v_f->>'mode', ''), 'mixed') end;
    if v_mode = 'choice' and v_kind <> 'choice' then v_mode := 'mixed'; end if;   -- 보기 없는 선택형은 만들지 않는다
    v_label := left(btrim(coalesce(v_f->>'label', '')), 30);
    if v_label = '' then v_label := '기입 항목'; end if;
    v_req := coalesce((v_f->>'required')::boolean, true);

    v_opts := null; v_multi := false;
    if v_kind = 'choice' then
      if coalesce(jsonb_typeof(v_f->'options'), '') <> 'array' then
        raise exception 'BAD_OPTIONS';
      end if;
      if jsonb_array_length(v_f->'options') not between 1 and 20 then
        raise exception 'BAD_OPTIONS';
      end if;
      select jsonb_agg(jsonb_build_object(
               'label', coalesce(nullif(left(btrim(coalesce(o->>'label', '')), 30), ''), '선택 ' || n),
               'x', least(1, greatest(0, coalesce((o->>'x')::numeric, 0))),
               'y', least(1, greatest(0, coalesce((o->>'y')::numeric, 0))),
               'w', least(1, greatest(0.001, coalesce((o->>'w')::numeric, 0.02))),
               'h', least(1, greatest(0.001, coalesce((o->>'h')::numeric, 0.02))),
               'must', coalesce(o->'must' = 'true'::jsonb, false)) order by n)
        into v_opts
        from jsonb_array_elements(v_f->'options') with ordinality as t(o, n);
      v_multi := coalesce((v_f->>'multi')::boolean, false);
      select count(*) into v_must from jsonb_array_elements(v_opts) as t(o) where t.o->'must' = 'true'::jsonb;
      if v_must > 1 and not v_multi then
        raise exception 'BAD_OPTIONS';   -- 하나만 고르는데 반드시 체크할 보기가 둘 이상이면 서명할 수 없다
      end if;
      if v_must > 0 then v_req := true; end if;
    end if;

    insert into esign.input_fields
      (document_id, signer_id, kind, label, purpose, input_mode, required, max_len,
       page, x_ratio, y_ratio, w_ratio, h_ratio, sort_order, options, multi, in_card)
    values
      (p_document_id, v_sid, v_kind, v_label,
       nullif(left(btrim(coalesce(v_f->>'purpose', '')), 80), ''),
       v_mode, v_req,
       least(300, greatest(1, coalesce((v_f->>'max_len')::int, 100))),
       greatest(1, coalesce((v_f->>'page')::int, 1)),
       least(1, greatest(0, coalesce((v_f->>'x')::numeric, 0))),
       least(1, greatest(0, coalesce((v_f->>'y')::numeric, 0))),
       least(1, greatest(0, coalesce((v_f->>'w')::numeric, 0.2))),
       least(1, greatest(0, coalesce((v_f->>'h')::numeric, 0.04))),
       v_i, v_opts, v_multi, coalesce(v_f->'in_card' <> 'false'::jsonb, true));
    v_i := v_i + 1;
  end loop;

  return jsonb_build_object('ok', true, 'count', v_i);
end $$;
revoke all on function public.esign_set_doc_inputs(uuid, jsonb) from public, anon;
grant execute on function public.esign_set_doc_inputs(uuid, jsonb) to authenticated, service_role;


-- ---------- 요청자: 서명자마다 「서명할 곳」 줄을 목록에 보일지 ----------
-- p_cards: [{ sign_token, card_sig }]  — 보내지 않은 서명자는 그대로(보이기)
create or replace function public.esign_set_signer_card(p_document_id uuid, p_cards jsonb)
returns jsonb language plpgsql security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare v_n int := 0; v_c jsonb;
begin
  if not esign.can_manage_doc(p_document_id) then
    return jsonb_build_object('ok', false, 'error', 'FORBIDDEN');
  end if;
  if jsonb_typeof(p_cards) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'BAD_CARDS');
  end if;
  for v_c in select * from jsonb_array_elements(p_cards) loop
    update esign.signers
       set card_sig = coalesce(v_c->'card_sig' <> 'false'::jsonb, true)
     where document_id = p_document_id and sign_token = v_c->>'sign_token';
    if found then v_n := v_n + 1; end if;
  end loop;
  return jsonb_build_object('ok', true, 'count', v_n);
end $$;
revoke all on function public.esign_set_signer_card(uuid, jsonb) from public, anon;
grant execute on function public.esign_set_signer_card(uuid, jsonb) to authenticated, service_role;

-- ---------- 서명자: 내 기입 항목 · 언어 · 목록 표시 ----------
-- v4 와 같고, 칸마다 in_card, 맨 위에 card_sig(내 「서명할 곳」 줄을 보일지)를 더한다
create or replace function public.esign_sign_inputs(p_token text)
returns jsonb language sql stable security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
  with me as (
    select s.id, s.document_id, s.lang, s.card_sig, d.status as doc_status
      from esign.signers s join esign.documents d on d.id = s.document_id
     where s.sign_token = p_token
     limit 1)
  select case when not exists (select 1 from me)
    then jsonb_build_object('ok', false, 'error', 'INVALID_TOKEN')
    else jsonb_build_object(
      'ok', true,
      'lang', (select lang from me),
      'card_sig', (select card_sig from me),
      'fields', coalesce((
        select jsonb_agg(jsonb_build_object(
                 'id', f.id, 'signer_id', f.signer_id, 'mine', f.signer_id = me.id,
                 'kind', f.kind, 'label', f.label, 'purpose', f.purpose, 'mode', f.input_mode,
                 'required', f.required, 'max_len', f.max_len,
                 'page', f.page, 'x', f.x_ratio, 'y', f.y_ratio, 'w', f.w_ratio, 'h', f.h_ratio,
                 'options', f.options, 'multi', f.multi, 'in_card', f.in_card,
                 'value', f.value) order by f.sort_order)
          from esign.input_fields f, me
         where f.document_id = me.document_id
           and (f.signer_id = me.id or me.doc_status = 'complete')), '[]'::jsonb))
  end;
$$;
revoke all on function public.esign_sign_inputs(text) from public;
grant execute on function public.esign_sign_inputs(text) to anon, authenticated, service_role;

-- ---------- 요청자: 문서의 기입 항목 · 값 · 목록 표시 ----------
-- v4 와 같고, 칸마다 in_card, 서명자마다 card_sig 를 더한다 (「복사해서 새로 보내기」가 그대로 가져간다)
create or replace function public.esign_doc_inputs(p_document_id uuid)
returns jsonb language plpgsql stable security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
begin
  if not esign.can_manage_doc(p_document_id) then
    return jsonb_build_object('ok', false, 'error', 'FORBIDDEN');
  end if;
  return jsonb_build_object('ok', true,
    'fields', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', f.id, 'signer_id', f.signer_id, 'signer_name', s.name,
               'kind', f.kind, 'label', f.label, 'purpose', f.purpose, 'mode', f.input_mode,
               'required', f.required, 'page', f.page,
               'x', f.x_ratio, 'y', f.y_ratio, 'w', f.w_ratio, 'h', f.h_ratio,
               'options', f.options, 'multi', f.multi, 'in_card', f.in_card,
               'value', f.value, 'filled_at', f.filled_at) order by s.order_index, f.sort_order)
        from esign.input_fields f join esign.signers s on s.id = f.signer_id
       where f.document_id = p_document_id), '[]'::jsonb),
    'signers', coalesce((
      select jsonb_agg(jsonb_build_object('id', s.id, 'card_sig', s.card_sig) order by s.order_index)
        from esign.signers s
       where s.document_id = p_document_id), '[]'::jsonb));
end $$;
revoke all on function public.esign_doc_inputs(uuid) from public, anon;
grant execute on function public.esign_doc_inputs(uuid) to authenticated, service_role;

-- 적용 확인: select public.esign_inputs_ready();  → version 6, card_prefs true
