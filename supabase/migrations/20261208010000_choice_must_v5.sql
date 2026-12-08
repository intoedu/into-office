-- ============================================================
-- 선택형 「반드시 체크」 보기 (서버 기능 버전 5)
--   · options[i].must = true 인 보기는 서명자가 반드시 체크해야 서명할 수 있다
--     예) 「□ 동의합니다 □ 동의하지 않습니다」에서 「동의합니다」만 반드시 체크
--   · 「반드시 체크」 보기가 하나라도 있는 선택형은 필수 항목이 된다
--   · 하나만 고르는 선택형(multi = false)에는 「반드시 체크」 보기를 하나만 둘 수 있다
--   · 서명자가 「반드시 체크」 보기를 빼고 내면 값을 비우고 MUST 로 돌려준다 → 서명도 트리거가 막는다
--
-- must 가 없는 기존 항목 · 이미 보낸 문서는 지금과 똑같이 동작한다.
-- 화면은 esign_inputs_ready 의 version 이 5 이상일 때만 「반드시 체크」를 보여 주므로,
-- 이 파일을 적용하기 전에도 화면 배포는 안전하다.
-- 여러 번 실행해도 같은 결과가 되도록 작성했다.
-- ============================================================

comment on column esign.input_fields.options is
  '선택형 보기 [{label, x, y, w, h, must}] — 문서의 □ 위치(페이지 대비 0~1 비율)와 이름, must = 반드시 체크해야 서명';

-- 「반드시 체크」 보기를 모두 골랐는지. p_value 는 정리된 값(「0」 · 「0,2」). must 보기가 없으면 true
create or replace function esign.choice_must_ok(p_options jsonb, p_value text)
returns boolean language sql immutable
set search_path to 'esign', 'public', 'pg_temp'
as $$
  select not exists (
    select 1
      from jsonb_array_elements(case when jsonb_typeof(p_options) = 'array' then p_options else '[]'::jsonb end)
             with ordinality as t(o, n)
     where t.o->'must' = 'true'::jsonb
       and not ((t.n - 1)::text = any (string_to_array(coalesce(p_value, ''), ','))));
$$;

-- ---------- 화면의 기능 확인 — version 5 부터 「반드시 체크」 ----------
create or replace function public.esign_inputs_ready()
returns jsonb language sql stable
as $$ select jsonb_build_object('ok', true, 'version', 5, 'marks', true, 'mark_areas', true, 'input_kinds', true, 'choice_must', true); $$;
grant execute on function public.esign_inputs_ready() to anon, authenticated, service_role;

-- ---------- 요청자: 기입 항목 저장 (문서 만든 직후 1회) ----------
-- p_fields: [{ sign_token, kind, label, purpose, mode, required, max_len, page, x, y, w, h,
--              options?: [{ label, x, y, w, h, must? }], multi? }]   — options · multi 는 선택형(choice)만
-- v4 와 같고, 보기의 must 를 저장한다 (must 가 있으면 필수 항목으로)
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
       page, x_ratio, y_ratio, w_ratio, h_ratio, sort_order, options, multi)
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
       v_i, v_opts, v_multi);
    v_i := v_i + 1;
  end loop;

  return jsonb_build_object('ok', true, 'count', v_i);
end $$;
revoke all on function public.esign_set_doc_inputs(uuid, jsonb) from public, anon;
grant execute on function public.esign_set_doc_inputs(uuid, jsonb) to authenticated, service_role;

-- ---------- 서명자: 값 제출 (서명 직전) ----------
-- p_values: { "<field id>": "값", ... }  — 빈 값은 비운다 (필수 항목이면 서명 때 막힌다)
-- v4 와 같고, 선택형에서 「반드시 체크」 보기를 빼면 값을 비우고 MUST 로 돌려준다
create or replace function public.esign_submit_inputs(p_token text, p_values jsonb)
returns jsonb language plpgsql security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare
  v_s    esign.signers%rowtype;
  v_doc  esign.documents%rowtype;
  v_f    esign.input_fields%rowtype;
  v_val  text;
  v_norm text;
  v_bad  jsonb := '[]'::jsonb;
begin
  select * into v_s from esign.signers where sign_token = p_token;
  if not found then return jsonb_build_object('ok', false, 'error', 'INVALID_TOKEN'); end if;
  if v_s.status = 'signed' then return jsonb_build_object('ok', false, 'error', 'ALREADY_SIGNED'); end if;
  select * into v_doc from esign.documents where id = v_s.document_id;
  if v_doc.status in ('complete','cancelled','expired') then
    return jsonb_build_object('ok', false, 'error', 'DOC_CLOSED');
  end if;
  if v_doc.deadline is not null and v_doc.deadline < now() then
    return jsonb_build_object('ok', false, 'error', 'DEADLINE_PASSED');
  end if;
  if jsonb_typeof(p_values) <> 'object' then
    return jsonb_build_object('ok', false, 'error', 'BAD_VALUES');
  end if;

  for v_f in select * from esign.input_fields where signer_id = v_s.id order by sort_order loop
    v_val := nullif(btrim(coalesce(p_values->>(v_f.id::text), '')), '');
    if v_val is not null then
      if v_f.input_mode in ('phone', 'bizno') then
        v_val := regexp_replace(v_val, '[^0-9]', '', 'g');
      elsif v_f.input_mode = 'account' then
        v_val := regexp_replace(v_val, '[[:space:]]+', ' ', 'g');
      end if;
    end if;
    if v_val is null then
      if v_f.required then v_bad := v_bad || jsonb_build_object('id', v_f.id, 'error', 'REQUIRED'); end if;
      update esign.input_fields set value = null, filled_at = null where id = v_f.id;
    elsif v_f.input_mode = 'choice' then
      v_norm := esign.choice_norm(v_f.options, v_f.multi, v_val);
      if v_norm is null then
        v_bad := v_bad || jsonb_build_object('id', v_f.id, 'error', 'INVALID');
      elsif not esign.choice_must_ok(v_f.options, v_norm) then
        v_bad := v_bad || jsonb_build_object('id', v_f.id, 'error', 'MUST');
        update esign.input_fields set value = null, filled_at = null where id = v_f.id;
      else
        update esign.input_fields set value = v_norm, filled_at = now() where id = v_f.id;
      end if;
    elsif not esign.input_value_ok(v_f.input_mode, v_val, v_f.max_len) then
      v_bad := v_bad || jsonb_build_object('id', v_f.id, 'error', 'INVALID');
    else
      update esign.input_fields set value = v_val, filled_at = now() where id = v_f.id;
    end if;
  end loop;

  if jsonb_array_length(v_bad) > 0 then
    return jsonb_build_object('ok', false, 'error', 'INPUTS_INVALID', 'fields', v_bad);
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.esign_submit_inputs(text, jsonb) from public;
grant execute on function public.esign_submit_inputs(text, jsonb) to anon, authenticated, service_role;

-- ---------- 필수 항목 · 「반드시 체크」 보기를 비운 채 서명하지 못하게 ----------
-- (화면을 우회해도 막힌다. 검사는 함수를 부르지 않고 이 안에서 — 트리거를 부르는 쪽의 권한과 상관없이)
create or replace function esign.block_sign_without_inputs()
returns trigger language plpgsql
set search_path to 'esign', 'public', 'pg_temp'
as $$
begin
  if new.status = 'signed' and old.status is distinct from 'signed'
     and exists (
       select 1 from esign.input_fields f
        where f.signer_id = new.id
          and ((f.required and f.value is null)
               or (f.input_mode = 'choice' and jsonb_typeof(f.options) = 'array' and exists (
                     select 1 from jsonb_array_elements(f.options) with ordinality as t(o, n)
                      where t.o->'must' = 'true'::jsonb
                        and not ((t.n - 1)::text = any (string_to_array(coalesce(f.value, ''), ',')))))))
  then
    raise exception 'INPUTS_REQUIRED' using hint = '필수 기입 항목을 먼저 입력해야 서명할 수 있습니다';
  end if;
  return new;
end $$;

create or replace trigger trg_block_sign_without_inputs
  before update of status on esign.signers
  for each row execute function esign.block_sign_without_inputs();
