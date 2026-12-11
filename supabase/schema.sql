-- Table / 席間 V1 社群資料庫（Supabase / Postgres）
-- 用法：Supabase 後台 → SQL Editor → 貼上整份 → Run。可以重複執行。
-- 登入方式：匿名登入（Authentication 要開啟 Allow anonymous sign-ins），不需要信箱。
--
-- 設計原則
--   1. 每一筆社群資料都帶 circle_id；V1 只有「台大」一個圈子，所有人都在裡面。
--   2. App 只透過下面的函式（RPC）讀寫，資料表本身不開放直接存取。
--   3. 函式一律用 auth.uid() 認人，前端送來的使用者 id 一概不信。

create extension if not exists pgcrypto;

-- ============ 資料表 ============
create table if not exists circles (
  id            serial primary key,
  slug          text unique not null,
  name          text not null,
  email_domains text[] not null default '{}'
);
insert into circles (slug, name, email_domains)
values ('ntu', '台大', array['ntu.edu.tw', 'g.ntu.edu.tw'])
on conflict (slug) do nothing;

-- 例外名單：組員用非台大信箱測試時加在這裡
create table if not exists allowed_emails (
  email     text primary key,
  circle_id int not null references circles(id)
);

create table if not exists profiles (
  id           uuid primary key,                 -- = auth.users.id
  circle_id    int  not null references circles(id),
  display_name text not null check (char_length(display_name) between 1 and 20),
  dept         text not null default '' check (char_length(dept) <= 20),
  title        text not null default '' check (char_length(title) <= 30),
  tribe        text not null default '',
  created_at   timestamptz not null default now()
);

create table if not exists boosts (
  id              bigserial primary key,
  circle_id       int  not null references circles(id),
  user_id         uuid not null references profiles(id) on delete cascade,
  restaurant_id   text not null,
  restaurant_name text not null,
  area            text not null default '',
  day             date not null default (now() at time zone 'Asia/Taipei')::date,
  weight          int  not null default 1,
  created_at      timestamptz not null default now(),
  unique (user_id, restaurant_id, day)           -- 同一人同一店一天一次
);

create table if not exists posts (
  id              bigserial primary key,
  circle_id       int  not null references circles(id),
  user_id         uuid not null references profiles(id) on delete cascade,
  restaurant_id   text not null default '',
  restaurant_name text not null check (char_length(restaurant_name) between 1 and 40),
  area            text not null default '',
  note            text not null default '' check (char_length(note) <= 300),
  tags            text[] not null default '{}',
  photo_path      text not null default '',
  created_at      timestamptz not null default now()
);

create table if not exists reactions (
  post_id    bigint not null references posts(id) on delete cascade,
  user_id    uuid   not null references profiles(id) on delete cascade,
  kind       text   not null default 'cheer' check (kind in ('cheer')),
  created_at timestamptz not null default now(),
  primary key (post_id, user_id, kind)
);

create table if not exists meetups (
  id              bigserial primary key,
  circle_id       int  not null references circles(id),
  host_id         uuid not null references profiles(id) on delete cascade,
  kind            text not null check (kind in ('meal', 'radar')),
  restaurant_id   text not null default '',
  restaurant_name text not null check (char_length(restaurant_name) between 1 and 40),
  area            text not null default '',
  starts_at       timestamptz not null,
  expires_at      timestamptz not null,
  capacity        int  not null check (capacity between 2 and 6),
  theme           text not null default '' check (char_length(theme) <= 40),
  status          text not null default 'open' check (status in ('open', 'cancelled')),
  created_at      timestamptz not null default now()
);

create table if not exists meetup_members (
  meetup_id bigint not null references meetups(id) on delete cascade,
  user_id   uuid   not null references profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (meetup_id, user_id)
);

create table if not exists activities (
  id              bigserial primary key,
  circle_id       int  not null references circles(id),
  actor_id        uuid not null references profiles(id) on delete cascade,
  verb            text not null check (verb in ('boost', 'post', 'meetup', 'radar', 'title')),
  restaurant_id   text not null default '',
  restaurant_name text not null default '',
  area            text not null default '',
  ref_id          bigint,
  extra           text not null default '',
  created_at      timestamptz not null default now()
);
create index if not exists activities_feed on activities (circle_id, id desc);

create table if not exists reports (
  id          bigserial primary key,
  reporter_id uuid not null references profiles(id) on delete cascade,
  target_type text not null check (target_type in ('user', 'post', 'meetup')),
  target_id   text not null,
  reason      text not null default '' check (char_length(reason) <= 300),
  created_at  timestamptz not null default now()
);

create table if not exists blocks (
  blocker_id uuid not null references profiles(id) on delete cascade,
  blocked_id uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id)
);

-- 好友（V1.1）：a < b 存一筆就代表兩人互為好友
create table if not exists friendships (
  a          uuid not null references profiles(id) on delete cascade,
  b          uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (a, b),
  check (a < b)
);

-- 好友邀請：只有一起吃過飯局的人才能互相邀請，避免被陌生人找上
create table if not exists friend_requests (
  from_id    uuid not null references profiles(id) on delete cascade,
  to_id      uuid not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (from_id, to_id)
);

-- 舊資料庫升級用：重複執行也不會出錯
alter table profiles add column if not exists friend_code text unique;
alter table meetups add column if not exists visibility text not null default 'public'
  check (visibility in ('public', 'friends', 'private'));
-- 舊資料庫：把可見範圍的規則換成三種（公開／好友／私人）
alter table meetups drop constraint if exists meetups_visibility_check;
alter table meetups add constraint meetups_visibility_check check (visibility in ('public', 'friends', 'private'));
-- 私人飯局的邀請連結代碼
alter table meetups add column if not exists invite_code text unique;

-- 個人頁（V1.2）：誰看得到、每則食記可以有多張照片與花費
alter table profiles add column if not exists profile_visibility text not null default 'public'
  check (profile_visibility in ('public', 'friends', 'private'));
-- V1.3：個人頁預設改成「全校同學」看得到（像 IG）。舊版預設是只給好友，第一次升級時把大家一起改過來，
-- 之後重跑這段不會再動到任何人自己選的設定
do $$
begin
  if exists (select 1 from information_schema.columns where table_name = 'profiles'
             and column_name = 'profile_visibility' and column_default like '%friends%') then
    update profiles set profile_visibility = 'public' where profile_visibility = 'friends';
    alter table profiles alter column profile_visibility set default 'public';
  end if;
end $$;
alter table posts add column if not exists extra_photos text[] not null default '{}';
alter table posts add column if not exists price int not null default 0;
alter table posts add column if not exists walk_minutes int not null default 0;

-- 飯局邀請（點名邀請好友，對方接受／婉拒）
create table if not exists meetup_invites (
  meetup_id    bigint not null references meetups(id) on delete cascade,
  user_id      uuid   not null references profiles(id) on delete cascade,
  invited_by   uuid   references profiles(id) on delete set null,
  status       text   not null default 'invited' check (status in ('invited', 'accepted', 'declined')),
  created_at   timestamptz not null default now(),
  responded_at timestamptz,
  primary key (meetup_id, user_id)
);

-- 通知（V1.4）：誰對你的食記有同感、好友邀請、飯局邀請、有人加入你的飯局
create table if not exists notifications (
  id         bigserial primary key,
  user_id    uuid   not null references profiles(id) on delete cascade,   -- 收到通知的人
  actor_id   uuid   not null references profiles(id) on delete cascade,   -- 做這件事的人
  kind       text   not null check (kind in ('cheer', 'friend_request', 'friend_added', 'meet_invite', 'meet_join')),
  post_id    bigint references posts(id) on delete cascade,
  meetup_id  bigint references meetups(id) on delete cascade,
  created_at timestamptz not null default now(),
  read_at    timestamptz
);
create index if not exists notifications_inbox on notifications (user_id, id desc);

-- 資料表只能透過函式存取
do $$
declare t text;
begin
  foreach t in array array['circles','allowed_emails','profiles','boosts','posts','reactions',
                           'meetups','meetup_members','activities','reports','blocks',
                           'friendships','friend_requests','meetup_invites','notifications'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon, authenticated', t);
  end loop;
end $$;

-- ============ 小工具 ============
create or replace function circle_for_email(p_email text) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select circle_id from allowed_emails where email = lower(p_email)),
    (select id from circles c where lower(split_part(p_email, '@', 2)) = any (c.email_domains) limit 1)
  );
$$;

-- 舊版的「只限台大信箱」檢查已取消（改用匿名登入）；重複執行時順便移除
drop trigger if exists table_email_check on auth.users;
drop function if exists block_outside_emails();

create or replace function my_circle() returns int
language plpgsql stable security definer set search_path = public as $$
declare c int;
begin
  select circle_id into c from profiles where id = auth.uid();
  if c is null then raise exception 'NO_PROFILE'; end if;
  return c;
end $$;

create or replace function is_blocked_between(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from blocks
                 where (blocker_id = a and blocked_id = b) or (blocker_id = b and blocked_id = a));
$$;

create or replace function are_friends(x uuid, y uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from friendships where a = least(x, y) and b = greatest(x, y));
$$;

create or replace function can_view_profile(viewer uuid, owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select viewer = owner or (
    not is_blocked_between(viewer, owner)
    and exists (select 1 from profiles o join profiles v on v.circle_id = o.circle_id
                where o.id = owner and v.id = viewer
                  and (o.profile_visibility = 'public'
                       or (o.profile_visibility = 'friends' and are_friends(viewer, owner)))));
$$;

create or replace function make_friends(x uuid, y uuid) returns void
language sql security definer set search_path = public as $$
  insert into friendships (a, b) values (least(x, y), greatest(x, y)) on conflict do nothing;
  delete from friend_requests where (from_id = x and to_id = y) or (from_id = y and to_id = x);
$$;

-- ============ 帳號 ============
create or replace function me() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('id', p.id, 'display_name', p.display_name, 'dept', p.dept,
                           'title', p.title, 'tribe', p.tribe, 'circle', c.name,
                           'profile_visibility', p.profile_visibility)
  from profiles p join circles c on c.id = p.circle_id where p.id = auth.uid();
$$;

create or replace function setup_profile(p_name text, p_dept text default '') returns json
language plpgsql security definer set search_path = public as $$
declare v_email text; v_circle int;
begin
  if auth.uid() is null then raise exception 'NOT_LOGGED_IN'; end if;
  if char_length(trim(coalesce(p_name, ''))) = 0 then raise exception 'NAME_REQUIRED'; end if;
  -- V1：所有人都加入「台大」圈子（有信箱且符合其他圈子時才分過去，留給未來擴張）
  select email into v_email from auth.users where id = auth.uid();
  v_circle := coalesce(circle_for_email(coalesce(v_email, '')), (select id from circles where slug = 'ntu'));
  insert into profiles (id, circle_id, display_name, dept)
  values (auth.uid(), v_circle, trim(p_name), trim(coalesce(p_dept, '')))
  on conflict (id) do update set display_name = excluded.display_name, dept = excluded.dept;
  return me();
end $$;

create or replace function set_title(p_title text, p_tribe text) returns json
language plpgsql security definer set search_path = public as $$
declare c int := my_circle();
begin
  update profiles set title = p_title, tribe = p_tribe where id = auth.uid();
  insert into activities (circle_id, actor_id, verb, extra) values (c, auth.uid(), 'title', p_title);
  return me();
end $$;

-- 刪除自己的所有社群資料（個資最少化：使用者隨時可以走）
create or replace function delete_my_data() returns void
language sql security definer set search_path = public as $$
  delete from profiles where id = auth.uid();
$$;

-- ============ 助力與排行榜 ============
create or replace function boost(p_restaurant_id text, p_name text, p_area text default '') returns json
language plpgsql security definer set search_path = public as $$
declare c int := my_circle(); new_id bigint;
begin
  insert into boosts (circle_id, user_id, restaurant_id, restaurant_name, area)
  values (c, auth.uid(), p_restaurant_id, p_name, coalesce(p_area, ''))
  on conflict (user_id, restaurant_id, day) do nothing
  returning id into new_id;
  if new_id is not null then
    insert into activities (circle_id, actor_id, verb, restaurant_id, restaurant_name, area)
    values (c, auth.uid(), 'boost', p_restaurant_id, p_name, coalesce(p_area, ''));
  end if;
  return json_build_object('new', new_id is not null);
end $$;

create or replace function my_boosts_today() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(restaurant_id), '{}') from boosts
  where user_id = auth.uid() and day = (now() at time zone 'Asia/Taipei')::date;
$$;

-- p_days = 0 → 全部期間
create or replace function leaderboard(p_days int default 7, p_limit int default 20)
returns table (restaurant_id text, restaurant_name text, area text, score bigint, boosters bigint)
language sql stable security definer set search_path = public as $$
  select b.restaurant_id, max(b.restaurant_name), max(b.area), sum(b.weight), count(distinct b.user_id)
  from boosts b
  where b.circle_id = my_circle()
    and (p_days = 0 or b.day > (now() at time zone 'Asia/Taipei')::date - p_days)
  group by b.restaurant_id
  order by sum(b.weight) desc, count(distinct b.user_id) desc, max(b.created_at) desc
  limit least(greatest(p_limit, 1), 100);
$$;

-- ============ 食記分享與同感 ============
drop function if exists share_post(text, text, text, text, text[], text);
create or replace function share_post(p_restaurant_id text, p_name text, p_area text, p_note text,
                                      p_tags text[] default '{}', p_photo text default '',
                                      p_extra_photos text[] default '{}', p_price int default 0,
                                      p_walk int default 0) returns bigint
language plpgsql security definer set search_path = public as $$
declare c int := my_circle(); pid bigint; x text;
begin
  foreach x in array (array[coalesce(p_photo, '')] || coalesce(p_extra_photos, '{}')) loop
    if x <> '' and split_part(x, '/', 1) <> auth.uid()::text then
      raise exception 'BAD_PHOTO_PATH';
    end if;
  end loop;
  insert into posts (circle_id, user_id, restaurant_id, restaurant_name, area, note, tags, photo_path,
                     extra_photos, price, walk_minutes)
  values (c, auth.uid(), coalesce(p_restaurant_id, ''), p_name, coalesce(p_area, ''),
          coalesce(p_note, ''), coalesce(p_tags[1:6], '{}'), coalesce(p_photo, ''),
          coalesce(p_extra_photos[1:4], '{}'), greatest(coalesce(p_price, 0), 0),
          greatest(coalesce(p_walk, 0), 0))
  returning id into pid;
  insert into activities (circle_id, actor_id, verb, restaurant_id, restaurant_name, area, ref_id)
  values (c, auth.uid(), 'post', coalesce(p_restaurant_id, ''), p_name, coalesce(p_area, ''), pid);
  return pid;
end $$;

create or replace function toggle_cheer(p_post bigint) returns boolean
language plpgsql security definer set search_path = public as $$
declare c int := my_circle();
begin
  if not exists (select 1 from posts where id = p_post and circle_id = c) then
    raise exception 'NOT_FOUND';
  end if;
  delete from reactions where post_id = p_post and user_id = auth.uid() and kind = 'cheer';
  if found then return false; end if;
  insert into reactions (post_id, user_id) values (p_post, auth.uid());
  return true;
end $$;

-- ============ 動態流 ============
drop function if exists feed(int, bigint);
create or replace function feed(p_limit int default 40, p_before bigint default null)
returns table (id bigint, verb text, created_at timestamptz, actor_id uuid, actor_name text,
               actor_dept text, actor_title text, restaurant_id text, restaurant_name text,
               area text, extra text, ref_id bigint, note text, tags text[], photo_path text,
               cheered boolean, cheer_names text[], meetup json, mine boolean, extra_photos text[])
language sql stable security definer set search_path = public as $$
  select a.id, a.verb, a.created_at, a.actor_id, p.display_name, p.dept, p.title,
         a.restaurant_id, a.restaurant_name, a.area, a.extra, a.ref_id,
         coalesce(po.note, ''), coalesce(po.tags, '{}'), coalesce(po.photo_path, ''),
         exists (select 1 from reactions r where r.post_id = po.id and r.user_id = auth.uid()),
         coalesce((select array_agg(pp.display_name order by r.created_at)
                   from (select * from reactions r2 where r2.post_id = po.id
                         and r2.user_id <> auth.uid() order by r2.created_at limit 2) r
                   join profiles pp on pp.id = r.user_id), '{}'),
         case when m.id is null then null else json_build_object(
           'id', m.id, 'kind', m.kind, 'starts_at', m.starts_at, 'expires_at', m.expires_at,
           'capacity', m.capacity, 'theme', m.theme, 'status', m.status,
           'count', (select count(*) from meetup_members mm where mm.meetup_id = m.id),
           'joined', exists (select 1 from meetup_members mm where mm.meetup_id = m.id and mm.user_id = auth.uid()))
         end,
         a.actor_id = auth.uid(),
         coalesce(po.extra_photos, '{}')
  from activities a
  join profiles p on p.id = a.actor_id
  left join posts po on a.verb = 'post' and po.id = a.ref_id
  left join meetups m on a.verb in ('meetup', 'radar') and m.id = a.ref_id
  where a.circle_id = my_circle()
    and (p_before is null or a.id < p_before)
    and not is_blocked_between(auth.uid(), a.actor_id)
    and (a.verb <> 'post' or po.id is not null)
    and (a.verb not in ('meetup', 'radar') or (m.status = 'open' and m.expires_at > now()))
  order by a.id desc
  limit least(greatest(p_limit, 1), 100);
$$;

-- ============ 吃飯組局與雷達 ============
drop function if exists create_meetup(text, text, text, timestamptz, int, text, boolean);
drop function if exists create_meetup(text, text, text, timestamptz, int, text, boolean, boolean);
create or replace function create_meetup(p_restaurant_id text, p_name text, p_area text,
                                         p_starts_at timestamptz, p_capacity int, p_theme text,
                                         p_radar boolean default false,
                                         p_friends_only boolean default false,
                                         p_private boolean default false) returns bigint
language plpgsql security definer set search_path = public as $$
declare c int := my_circle(); mid bigint; s timestamptz; e timestamptz;
begin
  if (select count(*) from meetups where host_id = auth.uid() and status = 'open' and expires_at > now()) >= 3 then
    raise exception 'TOO_MANY_OPEN';
  end if;
  if p_radar then
    s := now(); e := now() + interval '1 hour';
  else
    if p_starts_at < now() - interval '10 minutes' or p_starts_at > now() + interval '14 days' then
      raise exception 'BAD_TIME';
    end if;
    s := p_starts_at; e := p_starts_at + interval '2 hours';
  end if;
  insert into meetups (circle_id, host_id, kind, restaurant_id, restaurant_name, area,
                       starts_at, expires_at, capacity, theme, visibility)
  values (c, auth.uid(), case when p_radar then 'radar' else 'meal' end, coalesce(p_restaurant_id, ''),
          p_name, coalesce(p_area, ''), s, e, p_capacity, coalesce(p_theme, ''),
          case when p_private then 'private' when p_friends_only then 'friends' else 'public' end)
  returning id into mid;
  insert into meetup_members (meetup_id, user_id) values (mid, auth.uid());
  if p_private or p_friends_only then return mid; end if;   -- 好友／私人飯局不出現在校園動態
  insert into activities (circle_id, actor_id, verb, restaurant_id, restaurant_name, area, ref_id, extra)
  values (c, auth.uid(), case when p_radar then 'radar' else 'meetup' end, coalesce(p_restaurant_id, ''),
          p_name, coalesce(p_area, ''), mid, coalesce(p_theme, ''));
  return mid;
end $$;

create or replace function join_meetup(p_id bigint) returns json
language plpgsql security definer set search_path = public as $$
declare c int := my_circle(); m meetups%rowtype; n int;
begin
  select * into m from meetups where id = p_id and circle_id = c for update;
  if m.id is null then return json_build_object('ok', false, 'reason', '找不到這個飯局'); end if;
  if m.status <> 'open' or m.expires_at <= now() then
    return json_build_object('ok', false, 'reason', '這個飯局已經結束了');
  end if;
  if exists (select 1 from meetup_members mm where mm.meetup_id = p_id and is_blocked_between(auth.uid(), mm.user_id)) then
    return json_build_object('ok', false, 'reason', '無法加入這個飯局');
  end if;
  if exists (select 1 from meetup_members where meetup_id = p_id and user_id = auth.uid()) then
    return json_build_object('ok', true, 'reason', '');
  end if;
  if m.visibility = 'friends' and not are_friends(auth.uid(), m.host_id)
     and not exists (select 1 from meetup_invites where meetup_id = p_id and user_id = auth.uid()) then
    return json_build_object('ok', false, 'reason', '這是好友限定的飯局');
  end if;
  if m.visibility = 'private'
     and not exists (select 1 from meetup_invites where meetup_id = p_id and user_id = auth.uid()) then
    return json_build_object('ok', false, 'reason', '這是私人飯局，要收到邀請才能加入');
  end if;
  select count(*) into n from meetup_members where meetup_id = p_id;
  if n >= m.capacity then return json_build_object('ok', false, 'reason', '人數已滿'); end if;
  insert into meetup_members (meetup_id, user_id) values (p_id, auth.uid());
  update meetup_invites set status = 'accepted', responded_at = now()
  where meetup_id = p_id and user_id = auth.uid();
  return json_build_object('ok', true, 'reason', '');
end $$;

create or replace function leave_meetup(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from meetups where id = p_id and host_id = auth.uid()) then
    update meetups set status = 'cancelled' where id = p_id;   -- 主揪離開 = 取消
  else
    delete from meetup_members where meetup_id = p_id and user_id = auth.uid();
    update meetup_invites set status = 'declined', responded_at = now()
    where meetup_id = p_id and user_id = auth.uid();
  end if;
end $$;

-- 列出圈子裡還沒結束的飯局，含「和我的共同點」
drop function if exists open_meetups();
create or replace function open_meetups()
returns table (id bigint, kind text, host_id uuid, host_name text, restaurant_id text,
               restaurant_name text, area text, starts_at timestamptz, expires_at timestamptz,
               capacity int, theme text, member_names text[], joined boolean, mine boolean,
               shared_places text[], same_dept int, friends_only boolean, host_is_friend boolean,
               is_private boolean, invited boolean)
language sql stable security definer set search_path = public as $$
  select m.id, m.kind, m.host_id, h.display_name, m.restaurant_id, m.restaurant_name, m.area,
         m.starts_at, m.expires_at, m.capacity, m.theme,
         (select array_agg(p.display_name order by mm.joined_at) from meetup_members mm
            join profiles p on p.id = mm.user_id where mm.meetup_id = m.id),
         exists (select 1 from meetup_members mm where mm.meetup_id = m.id and mm.user_id = auth.uid()),
         m.host_id = auth.uid(),
         coalesce((select array_agg(distinct x.restaurant_name) from (
             select b.restaurant_name from boosts b
             where b.user_id = auth.uid()
               and b.restaurant_id in (select b2.restaurant_id from boosts b2
                                       join meetup_members mm on mm.user_id = b2.user_id
                                       where mm.meetup_id = m.id and b2.user_id <> auth.uid())
             limit 3) x), '{}'),
         (select count(*)::int from meetup_members mm join profiles p on p.id = mm.user_id
            where mm.meetup_id = m.id and p.id <> auth.uid() and p.dept <> ''
              and p.dept = (select dept from profiles where id = auth.uid())),
         m.visibility = 'friends',
         are_friends(auth.uid(), m.host_id),
         m.visibility = 'private',
         exists (select 1 from meetup_invites i where i.meetup_id = m.id and i.user_id = auth.uid()
                 and i.status = 'invited')
  from meetups m join profiles h on h.id = m.host_id
  where m.circle_id = my_circle() and m.status = 'open' and m.expires_at > now()
    and not is_blocked_between(auth.uid(), m.host_id)
    and (m.visibility = 'public' or m.host_id = auth.uid()
         or (m.visibility = 'friends' and are_friends(auth.uid(), m.host_id))
         or exists (select 1 from meetup_members mm where mm.meetup_id = m.id and mm.user_id = auth.uid())
         or exists (select 1 from meetup_invites i where i.meetup_id = m.id and i.user_id = auth.uid()
                    and i.status <> 'declined'))
  order by m.kind = 'radar' desc, m.starts_at;
$$;

-- 飯局成員（只有成員看得到完整名單，給破冰字卡用）
create or replace function meetup_members_of(p_id bigint)
returns table (user_id uuid, display_name text, dept text, title text, tribe text)
language sql stable security definer set search_path = public as $$
  select p.id, p.display_name, p.dept, p.title, p.tribe
  from meetup_members mm join profiles p on p.id = mm.user_id
  where mm.meetup_id = p_id
    and exists (select 1 from meetup_members me where me.meetup_id = p_id and me.user_id = auth.uid())
  order by mm.joined_at;
$$;

-- ============ 個人頁 ============
create or replace function set_profile_visibility(p_value text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform my_circle();
  if p_value not in ('public', 'friends', 'private') then raise exception 'BAD_VALUE'; end if;
  update profiles set profile_visibility = p_value where id = auth.uid();
end $$;

-- 個人頁上方：基本資料、口味相似度、愛店、總數
create or replace function profile_of(p_user uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare o profiles%rowtype; me uuid := auth.uid(); mine text[]; theirs text[]; common text[]; sim int;
begin
  perform my_circle();
  select * into o from profiles where id = p_user;
  if o.id is null then return json_build_object('ok', false, 'reason', '找不到這個人'); end if;
  if not can_view_profile(me, p_user) then
    return json_build_object('ok', false, 'reason',
      case when o.profile_visibility = 'friends' then '只有好友看得到 ' || o.display_name || ' 的個人頁'
           else o.display_name || ' 的個人頁不公開' end,
      'name', o.display_name, 'is_friend', are_friends(me, p_user));
  end if;
  select array_agg(distinct x) into mine from (
    select restaurant_id x from posts where user_id = me and restaurant_id <> ''
    union select restaurant_id from boosts where user_id = me) t;
  select array_agg(distinct x) into theirs from (
    select restaurant_id x from posts where user_id = p_user and restaurant_id <> ''
    union select restaurant_id from boosts where user_id = p_user) t;
  select array_agg(x) into common from unnest(coalesce(mine, '{}')) x where x = any(coalesce(theirs, '{}'));
  sim := case when coalesce(cardinality(mine), 0) + coalesce(cardinality(theirs), 0) = 0 then null
              else round(100.0 * coalesce(cardinality(common), 0)
                         / (select count(distinct y) from unnest(coalesce(mine, '{}') || coalesce(theirs, '{}')) y)) end;
  return json_build_object(
    'ok', true, 'user_id', o.id, 'name', o.display_name, 'dept', o.dept, 'title', o.title, 'tribe', o.tribe,
    'visibility', o.profile_visibility, 'is_me', o.id = me, 'is_friend', are_friends(me, p_user),
    'similarity', case when o.id = me then null else sim end,
    'common_places', coalesce((select array_agg(n) from (
        select distinct on (restaurant_id) restaurant_name n from posts
        where user_id = p_user and restaurant_id = any(coalesce(common, '{}')) limit 3) t), '{}'),
    'posts', (select count(*) from posts where user_id = p_user),
    'top_places', coalesce((select json_agg(json_build_object('restaurant_id', rid, 'name', n, 'count', k))
        from (select restaurant_id rid, max(restaurant_name) n, count(*) k from posts
              where user_id = p_user and restaurant_id <> '' group by restaurant_id
              order by count(*) desc, max(created_at) desc limit 3) t), '[]'::json));
end $$;

-- 個人頁的某個月：那個月分享的每一餐（拿來排飯 Dump、算數據卡）
create or replace function profile_posts(p_user uuid, p_year int, p_month int)
returns table (id bigint, restaurant_id text, restaurant_name text, area text, note text, tags text[],
               photo_path text, extra_photos text[], price int, walk_minutes int, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select po.id, po.restaurant_id, po.restaurant_name, po.area, po.note, po.tags, po.photo_path,
         po.extra_photos, po.price, po.walk_minutes, po.created_at
  from posts po
  where po.user_id = p_user and can_view_profile(auth.uid(), p_user)
    and po.created_at >= make_timestamptz(p_year, p_month, 1, 0, 0, 0, 'Asia/Taipei')
    and po.created_at < make_timestamptz(p_year, p_month, 1, 0, 0, 0, 'Asia/Taipei') + interval '1 month'
  order by po.created_at;
$$;

-- ============ 邀請與行程 ============
-- 主揪點名邀請好友（只能邀好友；已經在飯局裡的人略過）。回傳實際送出幾份邀請
create or replace function invite_friends(p_id bigint, p_users uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare m meetups%rowtype; n int := 0; u uuid;
begin
  select * into m from meetups where id = p_id and circle_id = my_circle();
  if m.id is null or m.host_id <> auth.uid() then raise exception 'NOT_HOST'; end if;
  if m.status <> 'open' or m.expires_at <= now() then raise exception 'MEETUP_CLOSED'; end if;
  foreach u in array coalesce(p_users, '{}') loop
    continue when u = auth.uid() or not are_friends(auth.uid(), u) or is_blocked_between(auth.uid(), u);
    continue when exists (select 1 from meetup_members where meetup_id = p_id and user_id = u);
    insert into meetup_invites (meetup_id, user_id, invited_by) values (p_id, u, auth.uid())
    on conflict (meetup_id, user_id) do update set status = 'invited', invited_by = auth.uid(),
                                                   created_at = now(), responded_at = null;
    n := n + 1;
  end loop;
  return n;
end $$;

-- 收到邀請的人：接受（＝加入，會檢查人數）或婉拒
create or replace function respond_invite(p_id bigint, p_accept boolean) returns json
language plpgsql security definer set search_path = public as $$
declare r json;
begin
  if not exists (select 1 from meetup_invites where meetup_id = p_id and user_id = auth.uid()) then
    return json_build_object('ok', false, 'reason', '找不到這份邀請');
  end if;
  if p_accept then
    r := join_meetup(p_id);
    return r;
  end if;
  update meetup_invites set status = 'declined', responded_at = now()
  where meetup_id = p_id and user_id = auth.uid();
  delete from meetup_members where meetup_id = p_id and user_id = auth.uid()
    and not exists (select 1 from meetups where id = p_id and host_id = auth.uid());
  return json_build_object('ok', true, 'reason', '已婉拒');
end $$;

-- 飯局的邀請連結代碼（主揪或成員都能拿，傳給還不是好友的人）
create or replace function meetup_invite_code(p_id bigint) returns text
language plpgsql security definer set search_path = public as $$
declare code text;
begin
  if not exists (select 1 from meetup_members where meetup_id = p_id and user_id = auth.uid()) then
    raise exception 'NOT_MEMBER';
  end if;
  select invite_code into code from meetups where id = p_id;
  while code is null loop
    code := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 10));
    begin
      update meetups set invite_code = code where id = p_id;
    exception when unique_violation then
      code := null;
    end;
  end loop;
  return code;
end $$;

-- 打開飯局邀請連結：等於收到邀請並接受
create or replace function join_by_invite_code(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare m meetups%rowtype; r json;
begin
  select * into m from meetups where invite_code = upper(trim(coalesce(p_code, ''))) and circle_id = my_circle();
  if m.id is null then return json_build_object('ok', false, 'reason', '這個飯局連結無效'); end if;
  if is_blocked_between(auth.uid(), m.host_id) then
    return json_build_object('ok', false, 'reason', '無法加入這個飯局');
  end if;
  insert into meetup_invites (meetup_id, user_id, invited_by) values (m.id, auth.uid(), m.host_id)
  on conflict (meetup_id, user_id) do update set status = 'invited', responded_at = null
    where meetup_invites.status <> 'accepted';
  r := join_meetup(m.id);
  return (r::jsonb || jsonb_build_object('id', m.id, 'name', m.restaurant_name))::json;
end $$;

-- 我的行程：我主揪的、我加入的、邀請我還沒回覆的（還沒結束的，含剛被取消的）
create or replace function my_schedule()
returns table (id bigint, kind text, restaurant_id text, restaurant_name text, area text,
               starts_at timestamptz, expires_at timestamptz, capacity int, theme text,
               host_id uuid, host_name text, visibility text, status text, my_role text,
               member_names text[], invited_count int, declined_count int)
language sql stable security definer set search_path = public as $$
  select m.id, m.kind, m.restaurant_id, m.restaurant_name, m.area, m.starts_at, m.expires_at,
         m.capacity, m.theme, m.host_id, h.display_name, m.visibility, m.status,
         case when m.host_id = auth.uid() then 'host'
              when exists (select 1 from meetup_members mm where mm.meetup_id = m.id and mm.user_id = auth.uid())
                then 'joined'
              else 'invited' end,
         (select array_agg(p.display_name order by mm.joined_at) from meetup_members mm
            join profiles p on p.id = mm.user_id where mm.meetup_id = m.id),
         (select count(*)::int from meetup_invites i where i.meetup_id = m.id and i.status = 'invited'),
         (select count(*)::int from meetup_invites i where i.meetup_id = m.id and i.status = 'declined')
  from meetups m join profiles h on h.id = m.host_id
  where m.circle_id = my_circle() and m.expires_at > now()
    and (exists (select 1 from meetup_members mm where mm.meetup_id = m.id and mm.user_id = auth.uid())
         or exists (select 1 from meetup_invites i where i.meetup_id = m.id and i.user_id = auth.uid()
                    and i.status = 'invited' and m.status = 'open'))
  order by m.starts_at;
$$;

-- 誰被邀請、回覆了沒（主揪和成員看得到）
create or replace function meetup_invites_of(p_id bigint)
returns table (user_id uuid, display_name text, status text)
language sql stable security definer set search_path = public as $$
  select p.id, p.display_name, i.status
  from meetup_invites i join profiles p on p.id = i.user_id
  where i.meetup_id = p_id
    and exists (select 1 from meetup_members me where me.meetup_id = p_id and me.user_id = auth.uid())
  order by i.status, i.created_at;
$$;

-- ============ 檢舉與封鎖 ============
create or replace function report(p_type text, p_target text, p_reason text) returns void
language sql security definer set search_path = public as $$
  insert into reports (reporter_id, target_type, target_id, reason)
  select auth.uid(), p_type, p_target, coalesce(p_reason, '') where my_circle() is not null;
$$;

create or replace function block_user(p_user uuid) returns void
language sql security definer set search_path = public as $$
  insert into blocks (blocker_id, blocked_id)
  select auth.uid(), p_user where p_user <> auth.uid() and my_circle() is not null
  on conflict do nothing;
  delete from friendships where a = least(auth.uid(), p_user) and b = greatest(auth.uid(), p_user);
  delete from friend_requests where (from_id = auth.uid() and to_id = p_user)
                                 or (from_id = p_user and to_id = auth.uid());
$$;

-- ============ 好友 ============
-- 我的好友碼（第一次用到時才產生）：放進好友連結與 QR code
create or replace function my_friend_code() returns text
language plpgsql security definer set search_path = public as $$
declare code text;
begin
  perform my_circle();
  select friend_code into code from profiles where id = auth.uid();
  while code is null loop
    code := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));
    begin
      update profiles set friend_code = code where id = auth.uid();
    exception when unique_violation then
      code := null;
    end;
  end loop;
  return code;
end $$;

-- 打開別人的好友連結 = 直接成為好友（連結是對方自己分享的）
create or replace function add_friend_by_code(p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare c int := my_circle(); other profiles%rowtype;
begin
  select * into other from profiles where friend_code = upper(trim(coalesce(p_code, ''))) and circle_id = c;
  if other.id is null then return json_build_object('ok', false, 'reason', '這個好友連結無效'); end if;
  if other.id = auth.uid() then return json_build_object('ok', false, 'reason', '這是你自己的好友連結'); end if;
  if is_blocked_between(auth.uid(), other.id) then
    return json_build_object('ok', false, 'reason', '無法加這位好友');
  end if;
  perform make_friends(auth.uid(), other.id);
  return json_build_object('ok', true, 'reason', '', 'name', other.display_name);
end $$;

-- 在飯局成員名單按「加好友」：只能邀一起吃過飯局的人；對方也邀過我就直接成為好友
create or replace function request_friend(p_user uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform my_circle();
  if p_user = auth.uid() or is_blocked_between(auth.uid(), p_user) then
    return json_build_object('ok', false, 'reason', '無法加這位好友');
  end if;
  if are_friends(auth.uid(), p_user) then return json_build_object('ok', true, 'reason', '已經是好友'); end if;
  if not exists (select 1 from meetup_members x join meetup_members y on x.meetup_id = y.meetup_id
                 where x.user_id = auth.uid() and y.user_id = p_user) then
    return json_build_object('ok', false, 'reason', '一起吃過飯局才能加好友');
  end if;
  if exists (select 1 from friend_requests where from_id = p_user and to_id = auth.uid()) then
    perform make_friends(auth.uid(), p_user);
    return json_build_object('ok', true, 'reason', '已成為好友');
  end if;
  insert into friend_requests (from_id, to_id) values (auth.uid(), p_user) on conflict do nothing;
  return json_build_object('ok', true, 'reason', '已送出邀請');
end $$;

create or replace function friend_requests_to_me()
returns table (user_id uuid, display_name text, dept text)
language sql stable security definer set search_path = public as $$
  select p.id, p.display_name, p.dept from friend_requests r join profiles p on p.id = r.from_id
  where r.to_id = auth.uid() order by r.created_at desc;
$$;

create or replace function respond_friend(p_user uuid, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from friend_requests where from_id = p_user and to_id = auth.uid()) then return; end if;
  if p_accept then
    perform make_friends(auth.uid(), p_user);
  else
    delete from friend_requests where from_id = p_user and to_id = auth.uid();
  end if;
end $$;

create or replace function my_friends()
returns table (user_id uuid, display_name text, dept text, title text)
language sql stable security definer set search_path = public as $$
  select p.id, p.display_name, p.dept, p.title
  from friendships f join profiles p on p.id = case when f.a = auth.uid() then f.b else f.a end
  where f.a = auth.uid() or f.b = auth.uid()
  order by p.display_name;
$$;

create or replace function remove_friend(p_user uuid) returns void
language sql security definer set search_path = public as $$
  delete from friendships where a = least(auth.uid(), p_user) and b = greatest(auth.uid(), p_user);
$$;

-- ============ 編輯已分享的食記（V1.4） ============
create or replace function update_post(p_post bigint, p_restaurant_id text, p_name text, p_area text, p_note text,
                                       p_tags text[] default '{}', p_photo text default '',
                                       p_extra_photos text[] default '{}', p_price int default 0,
                                       p_walk int default 0) returns boolean
language plpgsql security definer set search_path = public as $$
declare x text;
begin
  if not exists (select 1 from posts where id = p_post and user_id = auth.uid()) then return false; end if;
  foreach x in array (array[coalesce(p_photo, '')] || coalesce(p_extra_photos, '{}')) loop
    if x <> '' and split_part(x, '/', 1) <> auth.uid()::text then
      raise exception 'BAD_PHOTO_PATH';
    end if;
  end loop;
  update posts set restaurant_id = coalesce(p_restaurant_id, ''), restaurant_name = p_name,
                   area = coalesce(p_area, ''), note = coalesce(p_note, ''), tags = coalesce(p_tags[1:6], '{}'),
                   photo_path = coalesce(p_photo, ''), extra_photos = coalesce(p_extra_photos[1:4], '{}'),
                   price = greatest(coalesce(p_price, 0), 0), walk_minutes = greatest(coalesce(p_walk, 0), 0)
  where id = p_post and user_id = auth.uid();
  update activities set restaurant_id = coalesce(p_restaurant_id, ''), restaurant_name = p_name,
                        area = coalesce(p_area, '')
  where verb = 'post' and ref_id = p_post and actor_id = auth.uid();
  return true;
end $$;

-- ============ 通知（V1.4）：由觸發器自動產生，App 只負責讀 ============
create or replace function notify(p_user uuid, p_actor uuid, p_kind text, p_post bigint default null,
                                  p_meetup bigint default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_user is null or p_actor is null or p_user = p_actor or is_blocked_between(p_user, p_actor) then return; end if;
  -- 同一個人對同一件事只留一則（例如取消同感再按一次，不會洗版）
  delete from notifications where user_id = p_user and actor_id = p_actor and kind = p_kind
    and post_id is not distinct from p_post and meetup_id is not distinct from p_meetup;
  insert into notifications (user_id, actor_id, kind, post_id, meetup_id) values (p_user, p_actor, p_kind, p_post, p_meetup);
end $$;

create or replace function on_reaction_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform notify((select user_id from posts where id = new.post_id), new.user_id, 'cheer', new.post_id, null);
    return new;
  end if;
  delete from notifications where kind = 'cheer' and post_id = old.post_id and actor_id = old.user_id and read_at is null;
  return old;
end $$;
drop trigger if exists reactions_notify on reactions;
create trigger reactions_notify after insert or delete on reactions for each row execute function on_reaction_change();

create or replace function on_friend_request() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform notify(new.to_id, new.from_id, 'friend_request');
  return new;
end $$;
drop trigger if exists friend_requests_notify on friend_requests;
create trigger friend_requests_notify after insert on friend_requests for each row execute function on_friend_request();

create or replace function on_friendship() returns trigger
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return new; end if;
  perform notify(case when new.a = me then new.b else new.a end, me, 'friend_added');
  delete from notifications where kind = 'friend_request' and user_id = me and actor_id in (new.a, new.b);
  return new;
end $$;
drop trigger if exists friendships_notify on friendships;
create trigger friendships_notify after insert on friendships for each row execute function on_friendship();

create or replace function on_meetup_invite() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'invited' then
    perform notify(new.user_id, new.invited_by, 'meet_invite', null, new.meetup_id);
  end if;
  return new;
end $$;
drop trigger if exists meetup_invites_notify on meetup_invites;
create trigger meetup_invites_notify after insert on meetup_invites for each row execute function on_meetup_invite();

create or replace function on_meetup_join() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform notify((select host_id from meetups where id = new.meetup_id), new.user_id, 'meet_join', null, new.meetup_id);
  return new;
end $$;
drop trigger if exists meetup_members_notify on meetup_members;
create trigger meetup_members_notify after insert on meetup_members for each row execute function on_meetup_join();

create or replace function my_notifications(p_limit int default 30)
returns table (id bigint, kind text, actor_id uuid, actor_name text, post_id bigint, meetup_id bigint,
               restaurant_name text, created_at timestamptz, unread boolean)
language sql stable security definer set search_path = public as $$
  select n.id, n.kind, n.actor_id, p.display_name, n.post_id, n.meetup_id,
         coalesce(po.restaurant_name, m.restaurant_name, ''), n.created_at, n.read_at is null
  from notifications n
  join profiles p on p.id = n.actor_id
  left join posts po on po.id = n.post_id
  left join meetups m on m.id = n.meetup_id
  where n.user_id = auth.uid()
  order by n.id desc limit least(greatest(coalesce(p_limit, 30), 1), 100);
$$;

create or replace function unread_notifications() returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from notifications where user_id = auth.uid() and read_at is null;
$$;

create or replace function mark_notifications_read() returns void
language sql security definer set search_path = public as $$
  update notifications set read_at = now() where user_id = auth.uid() and read_at is null;
$$;

-- ============ 權限：函式只給登入的人用 ============
do $$
declare f text;
begin
  foreach f in array array[
    'me()', 'setup_profile(text, text)', 'set_title(text, text)', 'delete_my_data()',
    'boost(text, text, text)', 'my_boosts_today()', 'leaderboard(int, int)',
    'share_post(text, text, text, text, text[], text, text[], int, int)', 'toggle_cheer(bigint)',
    'feed(int, bigint)', 'create_meetup(text, text, text, timestamptz, int, text, boolean, boolean, boolean)',
    'join_meetup(bigint)', 'leave_meetup(bigint)', 'open_meetups()', 'meetup_members_of(bigint)',
    'report(text, text, text)', 'block_user(uuid)', 'my_friend_code()', 'add_friend_by_code(text)',
    'request_friend(uuid)', 'friend_requests_to_me()', 'respond_friend(uuid, boolean)', 'my_friends()',
    'remove_friend(uuid)', 'invite_friends(bigint, uuid[])', 'respond_invite(bigint, boolean)',
    'meetup_invite_code(bigint)', 'join_by_invite_code(text)', 'my_schedule()', 'meetup_invites_of(bigint)',
    'set_profile_visibility(text)', 'profile_of(uuid)', 'profile_posts(uuid, int, int)',
    'update_post(bigint, text, text, text, text, text[], text, text[], int, int)',
    'my_notifications(int)', 'unread_notifications()', 'mark_notifications_read()'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  foreach f in array array['circle_for_email(text)', 'my_circle()', 'is_blocked_between(uuid, uuid)',
                           'are_friends(uuid, uuid)', 'make_friends(uuid, uuid)', 'can_view_profile(uuid, uuid)',
                           'notify(uuid, uuid, text, bigint, bigint)', 'on_reaction_change()', 'on_friend_request()',
                           'on_friendship()', 'on_meetup_invite()', 'on_meetup_join()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;
