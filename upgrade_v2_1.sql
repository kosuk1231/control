-- ════════════════════════════════════════════════════════════
--  행사 운영 시스템 V2.1 업그레이드
--
--  실행: Supabase 대시보드 → SQL Editor → 전체 붙여넣고 Run
--  (여러 번 실행해도 안전합니다. 기존 데이터는 건드리지 않습니다.)
--
--  바뀌는 것
--   1) 행사별 "테이블당 정원" 저장 (events.table_capacity)
--      → 키오스크·배치 화면·조감도가 같은 정원을 씁니다
--   2) 체크인 좌석 자동배정(checkin_assign) 개선
--      · 내빈이 지정/착석한 좌석 번호는 참석자에게 주지 않음
--      · 내빈이 앉는 테이블(내빈 테이블)은 자동배정에서 제외
--      · [관리]에서 만든 빈 테이블도 자동배정 대상에 포함
--      · 준비된 테이블이 모두 차면 새 번호 테이블을 만들고 알림
--   3) 테이블 수동 배정(assign_table) 추가
--      · 두 단말이 동시에 같은 테이블에 배정해도 좌석번호 중복 없음
--   4) 좌석 사전배정(place_seat) 추가 — [좌석 사전배정] 화면용
--      · 내빈·참석자 모두 좌석 지정 / 다른 좌석으로 이동 / 서로 맞바꾸기 / 해제
-- ════════════════════════════════════════════════════════════

-- 1) 테이블당 정원 -------------------------------------------------
alter table public.events add column if not exists table_capacity int default 10;
alter table public.events add column if not exists layout_cols int default 0;
alter table public.events add column if not exists layout_rows int default 0;


-- 2) 좌석 문자열 도우미 ("3-5" → 테이블 "3", 좌석 "5") ---------------
create or replace function public.seat_table(p text)
returns text language sql immutable as $$
  select case when trim(coalesce(p,'')) ~ '^.+-[^-]+$'
              then regexp_replace(trim(p), '-[^-]*$', '')
              else trim(coalesce(p,'')) end;
$$;

create or replace function public.seat_num(p text)
returns text language sql immutable as $$
  select case when trim(coalesce(p,'')) ~ '^.+-[^-]+$'
              then substring(trim(p) from '[^-]+$')
              else null end;
$$;

-- 해당 테이블에서 비어 있는 가장 낮은 좌석 번호
-- (다른 참석자의 좌석 + 내빈의 지정석/착석 좌석을 모두 피함)
create or replace function public.next_free_seat(p_event bigint, p_table text, p_exclude bigint, p_max int)
returns int language sql stable
set search_path = public, pg_temp as $$
  select s
  from generate_series(1, greatest(coalesce(p_max,10), 30)) s
  where not exists (
          select 1 from public.attendees a
          where a.event_id = p_event
            and a.id <> coalesce(p_exclude, -1)
            and public.seat_table(a.table_no) = p_table
            and public.seat_num(a.table_no) = s::text)
    and not exists (
          select 1 from public.guests g
          where g.event_id = p_event
            and ( (public.seat_table(g.assigned_seat) = p_table and public.seat_num(g.assigned_seat) = s::text)
               or (public.seat_table(g.actual_seat)   = p_table and public.seat_num(g.actual_seat)   = s::text) ))
  order by s
  limit 1;
$$;


-- 3) 체크인 + 좌석 자동배정 ----------------------------------------
create or replace function public.checkin_assign(p_id bigint, p_capacity int default 10)
returns json language plpgsql security definer
set search_path = public, pg_temp as $$
declare
  v_att record; v_already boolean; v_seat text;
  v_table text; v_next int; v_cap int;
  v_overflow boolean := false; v_has_seats boolean;
begin
  select * into v_att from public.attendees where id = p_id for update;
  if not found then
    return json_build_object('success', false, 'message', '참석자를 찾을 수 없습니다');
  end if;

  -- 같은 행사의 좌석 배정을 한 줄로 세움 (동시 체크인 중복 방지)
  perform pg_advisory_xact_lock(v_att.event_id);

  v_already := coalesce(v_att.checked_in, false);
  v_seat    := coalesce(trim(v_att.table_no), '');

  -- 정원: 행사 설정값 우선, 없으면 단말이 보낸 값
  select coalesce(nullif(e.table_capacity, 0), p_capacity, 10) into v_cap
    from public.events e where e.id = v_att.event_id;
  v_cap := greatest(coalesce(v_cap, 10), 1);

  if v_seat ~ '^.+-[^-]+$' then
    null;  -- 이미 "테이블-좌석" 형식 → 그대로 사용
  else
    if v_seat <> '' then
      v_table := v_seat;  -- 테이블만 지정된 경우 → 좌석 번호만 채움
    else
      -- 자동 선택: 내빈 테이블을 뺀, 정원 미달인 가장 낮은 번호 테이블
      with tbls as (
        select distinct trim(s.row_label) as tbl
          from public.seats s
         where s.event_id = v_att.event_id and trim(coalesce(s.row_label,'')) <> ''
        union
        select distinct public.seat_table(a.table_no)
          from public.attendees a
         where a.event_id = v_att.event_id and trim(coalesce(a.table_no,'')) <> ''
      ), vip as (
        select distinct public.seat_table(q.x) as tbl from (
          select g.assigned_seat as x from public.guests g where g.event_id = v_att.event_id
          union all
          select g.actual_seat from public.guests g where g.event_id = v_att.event_id
        ) q where trim(coalesce(q.x,'')) <> ''
      )
      select t.tbl into v_table
        from tbls t
       where t.tbl ~ '^[0-9]+$'
         and t.tbl not in (select v.tbl from vip v)
         and (select count(*) from public.attendees a
               where a.event_id = v_att.event_id
                 and public.seat_table(a.table_no) = t.tbl)
             < least(v_cap, coalesce(nullif(
                 (select count(*) from public.seats s
                   where s.event_id = v_att.event_id and trim(s.row_label) = t.tbl), 0), v_cap))
       order by t.tbl::int
       limit 1;

      -- 전부 찼거나 테이블이 없으면 다음 번호 테이블 신설
      if v_table is null then
        select exists(select 1 from public.seats s where s.event_id = v_att.event_id) into v_has_seats;
        select (coalesce(max(u.tbl::int), 0) + 1)::text into v_table from (
          select trim(s.row_label) as tbl from public.seats s where s.event_id = v_att.event_id
          union
          select public.seat_table(a.table_no) from public.attendees a where a.event_id = v_att.event_id
          union
          select public.seat_table(g.assigned_seat) from public.guests g where g.event_id = v_att.event_id
          union
          select public.seat_table(g.actual_seat) from public.guests g where g.event_id = v_att.event_id
        ) u where u.tbl ~ '^[0-9]+$';
        v_overflow := v_has_seats;  -- 준비된 테이블이 있었는데 넘친 경우만 알림
      end if;
    end if;

    v_next := public.next_free_seat(v_att.event_id, v_table, v_att.id, v_cap);
    v_seat := v_table || '-' || coalesce(v_next, 1);
  end if;

  update public.attendees
     set checked_in = true,
         checked_in_at = coalesce(checked_in_at, now()),
         table_no = v_seat
   where id = p_id;

  return json_build_object(
    'success', true,
    'already', v_already,
    'overflow', v_overflow,
    'name', v_att.name,
    'table_no', v_seat,
    'message', v_att.name || ' 님 체크인 완료 (좌석 ' || v_seat || ')'
  );
end; $$;


-- 4) 테이블 수동 배정 (좌석번호 중복 방지) ---------------------------
create or replace function public.assign_table(p_id bigint, p_table text)
returns json language plpgsql security definer
set search_path = public, pg_temp as $$
declare v_att record; v_table text; v_next int; v_seat text;
begin
  select * into v_att from public.attendees where id = p_id for update;
  if not found then
    return json_build_object('success', false, 'message', '참석자를 찾을 수 없습니다');
  end if;
  v_table := trim(coalesce(p_table, ''));
  if v_table = '' then
    return json_build_object('success', false, 'message', '테이블 번호가 없습니다');
  end if;

  perform pg_advisory_xact_lock(v_att.event_id);

  v_next := public.next_free_seat(v_att.event_id, v_table, v_att.id, 30);
  v_seat := v_table || '-' || coalesce(v_next, 1);
  update public.attendees set table_no = v_seat where id = p_id;

  return json_build_object('success', true, 'name', v_att.name, 'table_no', v_seat,
    'message', v_att.name || ' → ' || v_seat || ' 배정');
end; $$;


-- 5) 좌석 사전배정 / 이동 / 맞바꾸기 (내빈·참석자 공용) ---------------
--    p_kind : 'guest'(내빈 → 지정좌석) 또는 'attendee'(참석자 → 좌석)
--    p_seat : '3-5'(좌석 지정) · '3'(그 테이블 빈자리 자동) · ''(배정 해제)
--    p_swap : 대상 좌석에 다른 사람이 있을 때 true면 서로 자리를 바꿈
create or replace function public.place_seat(p_event bigint, p_kind text, p_id bigint, p_seat text, p_swap boolean default false)
returns json language plpgsql security definer
set search_path = public, pg_temp as $$
declare
  v_seat text := trim(coalesce(p_seat, ''));
  v_old text; v_name text;
  v_okind text; v_oid bigint; v_oname text;
  v_sitname text;
begin
  if p_kind not in ('guest', 'attendee') then
    return json_build_object('success', false, 'message', '대상 구분이 올바르지 않습니다');
  end if;

  perform pg_advisory_xact_lock(p_event);

  if p_kind = 'guest' then
    select g.name, trim(coalesce(g.assigned_seat, '')) into v_name, v_old
      from public.guests g where g.id = p_id and g.event_id = p_event for update;
  else
    select a.name, trim(coalesce(a.table_no, '')) into v_name, v_old
      from public.attendees a where a.id = p_id and a.event_id = p_event for update;
  end if;
  if not found then
    return json_build_object('success', false, 'message', '대상을 찾을 수 없습니다');
  end if;

  -- 배정 해제
  if v_seat = '' then
    if p_kind = 'guest' then update public.guests set assigned_seat = '' where id = p_id;
    else update public.attendees set table_no = '' where id = p_id; end if;
    return json_build_object('success', true, 'seat', '', 'message', v_name || ' 님 배정 해제');
  end if;

  -- 테이블만 지정 → 그 테이블의 빈 좌석 번호 자동
  if v_seat !~ '^.+-[^-]+$' then
    if public.seat_table(v_old) = v_seat and public.seat_num(v_old) is not null then
      return json_build_object('success', true, 'seat', v_old, 'message', v_name || ' 님은 이미 ' || v_old || ' 좌석입니다');
    end if;
    v_seat := v_seat || '-' || coalesce(
      public.next_free_seat(p_event, v_seat, case when p_kind = 'attendee' then p_id end, 30), 1);
  end if;

  if v_seat = v_old then
    return json_build_object('success', true, 'seat', v_seat, 'message', v_name || ' 님은 이미 ' || v_seat || ' 좌석입니다');
  end if;

  -- 지금 다른 내빈이 실제로 앉아 있는 좌석은 여기서 건드리지 않음
  select g.name into v_sitname
    from public.seats s join public.guests g on g.id = s.occupant_id
   where s.event_id = p_event and s.seat_no = v_seat
     and not (p_kind = 'guest' and s.occupant_id = p_id)
     and trim(coalesce(g.assigned_seat, '')) <> v_seat;
  if v_sitname is not null then
    return json_build_object('success', false,
      'message', v_seat || ' 좌석에는 지금 ' || v_sitname || ' 님이 앉아 있습니다. [내빈 의전 → 좌석안내]에서 먼저 처리하세요');
  end if;

  -- 대상 좌석에 이미 배정된 사람 (본인 제외)
  select 'guest', g.id, g.name into v_okind, v_oid, v_oname
    from public.guests g
   where g.event_id = p_event and trim(coalesce(g.assigned_seat, '')) = v_seat
     and not (p_kind = 'guest' and g.id = p_id)
   limit 1;
  if v_oid is null then
    select 'attendee', a.id, a.name into v_okind, v_oid, v_oname
      from public.attendees a
     where a.event_id = p_event and trim(coalesce(a.table_no, '')) = v_seat
       and not (p_kind = 'attendee' and a.id = p_id)
     limit 1;
  end if;

  if v_oid is not null then
    if not coalesce(p_swap, false) then
      return json_build_object('success', false, 'occupied', true,
        'occupant', v_oname, 'occupant_kind', v_okind, 'seat', v_seat,
        'message', v_seat || ' 좌석에는 ' || v_oname || ' 님이 배정되어 있습니다');
    end if;
    -- 맞바꾸기: 원래 있던 사람은 옮겨오는 사람의 이전 좌석으로 (없으면 미배정)
    if v_okind = 'guest' then
      update public.guests set assigned_seat = v_old where id = v_oid;
    else
      update public.attendees set table_no = v_old where id = v_oid;
    end if;
  end if;

  if p_kind = 'guest' then update public.guests set assigned_seat = v_seat where id = p_id;
  else update public.attendees set table_no = v_seat where id = p_id; end if;

  -- 내빈 좌석은 좌석안내 화면에 보이도록 좌석표에 없으면 만들어 둠
  insert into public.seats(event_id, seat_no, row_label, seat_order)
  select p_event, x.seat, public.seat_table(x.seat),
         case when public.seat_num(x.seat) ~ '^[0-9]+$' then public.seat_num(x.seat)::int else 0 end
    from (select v_seat as seat where p_kind = 'guest'
          union
          select v_old where v_oid is not null and v_okind = 'guest' and v_old ~ '^.+-[^-]+$') x
  on conflict (event_id, seat_no) do nothing;

  return json_build_object('success', true, 'seat', v_seat, 'swapped', v_oid is not null,
    'message', case when v_oid is not null
      then v_name || ' ↔ ' || v_oname || ' 자리 바꿈 (' || v_seat || ')'
      else v_name || ' → ' || v_seat || ' 배정' end);
end; $$;


-- 6) 권한 ----------------------------------------------------------
grant execute on function public.place_seat(bigint, text, bigint, text, boolean) to anon, authenticated;
grant execute on function public.seat_table(text)                          to anon, authenticated;
grant execute on function public.seat_num(text)                            to anon, authenticated;
grant execute on function public.next_free_seat(bigint, text, bigint, int) to anon, authenticated;
grant execute on function public.checkin_assign(bigint, int)               to anon, authenticated;
grant execute on function public.assign_table(bigint, text)                to anon, authenticated;

-- API가 새 컬럼·함수를 바로 인식하도록 갱신
notify pgrst, 'reload schema';
