-- ============================================================
-- 기입 방법 추가 (서버 기능 버전 4)
--   · birth   생년월일   값 YYYY-MM-DD (1900-01-01 ~ 오늘). 화면에는 1990.01.01
--   · bizno   사업자등록번호  값 숫자 10자리 + 검증 숫자(국세청 규칙). 화면에는 123-45-67890
--   · account 정산 계좌  값 「은행 이름 + 빈칸 + 계좌번호(숫자 · 하이픈, 숫자 6~16자리)」
--   · url     웹 주소    공백 없이, 주소 부분에 점(.)이 있어야 한다. http(s):// 는 있어도 없어도 된다
--   · choice  선택형     문서의 □ 들(options) 중에서 고른다. 값은 고른 보기 번호 「0」 · 「0,2」(multi 일 때)
--
-- 기존 항목 · 이미 보낸 문서는 그대로 동작한다. 화면은 esign_inputs_ready 의 version 이 4 이상일 때만
-- 새 기입 방법을 보여 주므로, 이 파일을 적용하기 전에도 화면 배포는 안전하다.
-- 여러 번 실행해도 같은 결과가 되도록 작성했다.
-- ============================================================

-- ---------- 표 ----------
alter table esign.input_fields add column if not exists options jsonb;
alter table esign.input_fields add column if not exists multi boolean not null default false;
comment on column esign.input_fields.options is '선택형 보기 [{label, x, y, w, h}] — 문서의 □ 위치(페이지 대비 0~1 비율)와 이름';
comment on column esign.input_fields.multi is '선택형: 여러 개 고를 수 있는지';

-- kind · input_mode 의 허용 값 넓히기 (처음 만들 때 자동으로 붙은 이름이 무엇이든 찾아서 바꾼다)
do $$
declare r record;
begin
  for r in
    select distinct c.conname
      from pg_constraint c
      join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any (c.conkey)
     where c.conrelid = 'esign.input_fields'::regclass
       and c.contype = 'c'
       and a.attname in ('kind', 'input_mode')
  loop
    execute format('alter table esign.input_fields drop constraint %I', r.conname);
  end loop;
end $$;
alter table esign.input_fields add constraint input_fields_kind_check
  check (kind in ('phone','address','date','email','name','number','text','custom',
                  'birth','bizno','account','url','choice'));
alter table esign.input_fields add constraint input_fields_input_mode_check
  check (input_mode in ('digits','letters','mixed','phone','email','date',
                        'birth','bizno','account','url','choice'));

-- ---------- 값 검사 ----------
-- 사업자등록번호 검증 숫자: 앞 9자리 × (1,3,7,1,3,7,1,3,5) 의 합 + (9번째 숫자 × 5 의 십의 자리)
create or replace function esign.bizno_ok(p text)
returns boolean language plpgsql immutable
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare
  w int[] := array[1,3,7,1,3,7,1,3,5];
  s int := 0;
  i int;
begin
  if p is null or p !~ '^[0-9]{10}$' then return false; end if;
  for i in 1..9 loop
    s := s + substr(p, i, 1)::int * w[i];
  end loop;
  s := s + (substr(p, 9, 1)::int * 5) / 10;
  return (10 - s % 10) % 10 = substr(p, 10, 1)::int;
end $$;

-- 선택형 값 정리: 보기 번호만, 겹치지 않게, 작은 번호부터. 맞지 않으면 null
create or replace function esign.choice_norm(p_options jsonb, p_multi boolean, p_value text)
returns text language plpgsql immutable
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare
  v_n   int := case when jsonb_typeof(p_options) = 'array' then jsonb_array_length(p_options) else 0 end;
  v_arr int[];
begin
  if p_value is null or p_value !~ '^[0-9]{1,2}(,[0-9]{1,2})*$' then return null; end if;
  select array_agg(distinct x order by x) into v_arr
    from unnest(string_to_array(p_value, ',')::int[]) as x;
  if v_arr is null or exists (select 1 from unnest(v_arr) as x where x < 0 or x >= v_n) then return null; end if;
  if not coalesce(p_multi, false) and array_length(v_arr, 1) > 1 then return null; end if;
  return array_to_string(v_arr, ',');
end $$;

-- 오늘 날짜(current_date)를 쓰므로 stable
create or replace function esign.input_value_ok(p_mode text, p_value text, p_max int)
returns boolean language plpgsql stable
set search_path to 'esign', 'public', 'pg_temp'
as $$
begin
  if p_value is null or char_length(btrim(p_value)) not between 1 and coalesce(p_max, 100) then
    return false;
  end if;
  return case p_mode
    when 'digits'  then p_value ~ '^[0-9]+$'
    when 'phone'   then p_value ~ '^0[0-9]{8,10}$'
    when 'letters' then p_value !~ '[0-9]'
    when 'mixed'   then true
    when 'email'   then p_value ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
    when 'date'    then p_value ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
                    and to_char(p_value::date, 'YYYY-MM-DD') = p_value
    when 'birth'   then p_value ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
                    and to_char(p_value::date, 'YYYY-MM-DD') = p_value
                    and p_value::date between date '1900-01-01' and current_date
    when 'bizno'   then esign.bizno_ok(p_value)
    when 'account' then p_value ~ '^[^0-9[:space:]][^0-9]{0,19} [0-9][0-9-]{4,28}[0-9]$'
                    and char_length(regexp_replace(p_value, '[^0-9]', '', 'g')) between 6 and 16
    when 'url'     then p_value ~* '^(https?://)?[^[:space:]/?#]+\.[^[:space:]/?#]+([/?#][^[:space:]]*)?$'
    when 'choice'  then p_value ~ '^[0-9]{1,2}(,[0-9]{1,2})*$'
    else false
  end;
exception when others then
  return false;   -- 2026-02-30 같은 없는 날짜
end $$;

-- ---------- 화면의 기능 확인 — version 4 부터 새 기입 방법 ----------
create or replace function public.esign_inputs_ready()
returns jsonb language sql stable
as $$ select jsonb_build_object('ok', true, 'version', 4, 'marks', true, 'mark_areas', true, 'input_kinds', true); $$;
grant execute on function public.esign_inputs_ready() to anon, authenticated, service_role;

-- ---------- 요청자: 기입 항목 저장 (문서 만든 직후 1회) ----------
-- p_fields: [{ sign_token, kind, label, purpose, mode, required, max_len, page, x, y, w, h,
--              options?: [{ label, x, y, w, h }], multi? }]   — options · multi 는 선택형(choice)만
create or replace function public.esign_set_doc_inputs(p_document_id uuid, p_fields jsonb)
returns jsonb language plpgsql security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
declare
  v_doc   esign.documents%rowtype;
  v_f     jsonb;
  v_sid   uuid;
  v_kind  text; v_mode text; v_label text;
  v_opts  jsonb; v_multi boolean;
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
               'h', least(1, greatest(0.001, coalesce((o->>'h')::numeric, 0.02)))) order by n)
        into v_opts
        from jsonb_array_elements(v_f->'options') with ordinality as t(o, n);
      v_multi := coalesce((v_f->>'multi')::boolean, false);
    end if;

    insert into esign.input_fields
      (document_id, signer_id, kind, label, purpose, input_mode, required, max_len,
       page, x_ratio, y_ratio, w_ratio, h_ratio, sort_order, options, multi)
    values
      (p_document_id, v_sid, v_kind, v_label,
       nullif(left(btrim(coalesce(v_f->>'purpose', '')), 80), ''),
       v_mode, coalesce((v_f->>'required')::boolean, true),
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

-- ---------- 서명자: 내 기입 항목 · 언어 (보기 · 여러 개 고르기 포함) ----------
create or replace function public.esign_sign_inputs(p_token text)
returns jsonb language sql stable security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
  with me as (
    select s.id, s.document_id, s.lang, d.status as doc_status
      from esign.signers s join esign.documents d on d.id = s.document_id
     where s.sign_token = p_token
     limit 1)
  select case when not exists (select 1 from me)
    then jsonb_build_object('ok', false, 'error', 'INVALID_TOKEN')
    else jsonb_build_object(
      'ok', true,
      'lang', (select lang from me),
      'fields', coalesce((
        select jsonb_agg(jsonb_build_object(
                 'id', f.id, 'signer_id', f.signer_id, 'mine', f.signer_id = me.id,
                 'kind', f.kind, 'label', f.label, 'purpose', f.purpose, 'mode', f.input_mode,
                 'required', f.required, 'max_len', f.max_len,
                 'page', f.page, 'x', f.x_ratio, 'y', f.y_ratio, 'w', f.w_ratio, 'h', f.h_ratio,
                 'options', f.options, 'multi', f.multi,
                 'value', f.value) order by f.sort_order)
          from esign.input_fields f, me
         where f.document_id = me.document_id
           and (f.signer_id = me.id or me.doc_status = 'complete')), '[]'::jsonb))
  end;
$$;
revoke all on function public.esign_sign_inputs(text) from public;
grant execute on function public.esign_sign_inputs(text) to anon, authenticated, service_role;

-- ---------- 서명자: 값 제출 (서명 직전) ----------
-- p_values: { "<field id>": "값", ... }  — 빈 값은 비운다 (필수 항목이면 서명 때 막힌다)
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

-- ---------- 요청자: 문서의 기입 항목 · 값 (보기 · 여러 개 고르기 포함) ----------
create or replace function public.esign_doc_inputs(p_document_id uuid)
returns jsonb language plpgsql stable security definer
set search_path to 'esign', 'public', 'pg_temp'
as $$
begin
  if not esign.can_manage_doc(p_document_id) then
    return jsonb_build_object('ok', false, 'error', 'FORBIDDEN');
  end if;
  return jsonb_build_object('ok', true, 'fields', coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', f.id, 'signer_id', f.signer_id, 'signer_name', s.name,
             'kind', f.kind, 'label', f.label, 'purpose', f.purpose, 'mode', f.input_mode,
             'required', f.required, 'page', f.page,
             'x', f.x_ratio, 'y', f.y_ratio, 'w', f.w_ratio, 'h', f.h_ratio,
             'options', f.options, 'multi', f.multi,
             'value', f.value, 'filled_at', f.filled_at) order by s.order_index, f.sort_order)
      from esign.input_fields f join esign.signers s on s.id = f.signer_id
     where f.document_id = p_document_id), '[]'::jsonb));
end $$;
revoke all on function public.esign_doc_inputs(uuid) from public, anon;
grant execute on function public.esign_doc_inputs(uuid) to authenticated, service_role;
