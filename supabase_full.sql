-- =====================================================================
--  MY KHATA — FULL SUPABASE SQL  (OLD + NEW)
--  Run in: Supabase Dashboard > SQL Editor > New query > Run
--
--  PART A  = OLD schema (restored from cloud.js / admin.html / script.js)
--  PART B  = NEW Customer Portal schema
--
--  SAFE TO RE-RUN: only "create ... if not exists", "create or replace"
--  and "drop policy if exists". No table is dropped. No data is deleted.
--  Your existing Auth users, khata_data, profiles, ads are untouched.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- =====================================================================
-- PART A — OLD SCHEMA
-- =====================================================================

-- ---------- A1. profiles (one row per login account) -----------------
create table if not exists public.profiles (
  id             uuid primary key references auth.users(id) on delete cascade,
  email          text,
  shop_name      text,
  customer_count integer not null default 0,
  plan           text    not null default 'none',
  plan_expires_at timestamptz,
  is_admin       boolean not null default false,
  created_at     timestamptz not null default now()
);
alter table public.profiles add column if not exists email text;
alter table public.profiles add column if not exists shop_name text;
alter table public.profiles add column if not exists customer_count integer not null default 0;
alter table public.profiles add column if not exists plan text not null default 'none';
alter table public.profiles add column if not exists plan_expires_at timestamptz;
alter table public.profiles add column if not exists is_admin boolean not null default false;
alter table public.profiles add column if not exists created_at timestamptz not null default now();

-- ---------- A2. khata_data (cloud copy of each user's app data) ------
create table if not exists public.khata_data (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  data       jsonb   not null default '{}'::jsonb,
  version    integer not null default 1,
  updated_at timestamptz not null default now()
);

-- ---------- A3. devices (logged-in phones / PCs) ---------------------
create table if not exists public.devices (
  user_id    uuid not null references auth.users(id) on delete cascade,
  device_key text not null,
  name       text,
  city       text,
  country    text,
  last_seen  timestamptz not null default now(),
  created_at timestamptz not null default now(),
  primary key (user_id, device_key)
);

-- ---------- A4. ads + votes ------------------------------------------
create table if not exists public.ads (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  title      text not null,
  detail     text,
  link       text not null,
  comment    text,
  status     text not null default 'pending' check (status in ('pending','approved','rejected')),
  likes      integer not null default 0,
  reports    integer not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists ads_status_idx on public.ads(status, created_at desc);

create table if not exists public.ad_votes (
  ad_id   uuid not null references public.ads(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  kind    text not null check (kind in ('like','report')),
  primary key (ad_id, user_id, kind)
);

-- ---------- A5. helper: is current user admin? -----------------------
create or replace function public.is_admin()
returns boolean language sql stable security definer
set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;

-- ---------- A6. auto-create profile on sign-up -----------------------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  insert into public.profiles (id, email)
  values (new.id, new.email)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- back-fill profiles for accounts that already exist
insert into public.profiles (id, email)
select u.id, u.email from auth.users u
on conflict (id) do nothing;

-- ---------- A7. RLS for old tables -----------------------------------
alter table public.profiles  enable row level security;
alter table public.khata_data enable row level security;
alter table public.devices   enable row level security;
alter table public.ads       enable row level security;
alter table public.ad_votes  enable row level security;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated using (id = auth.uid() or public.is_admin());

drop policy if exists khata_select on public.khata_data;
create policy khata_select on public.khata_data
  for select to authenticated using (user_id = auth.uid());

drop policy if exists khata_delete on public.khata_data;
create policy khata_delete on public.khata_data
  for delete to authenticated using (user_id = auth.uid());
-- (insert/update only through push_data())

-- devices, ads, ad_votes: no direct policies; access only through the RPCs below.

-- ---------- A8. push_data : sync with conflict detection -------------
create or replace function public.push_data(p_data jsonb, p_base integer, p_shop text)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  uid uuid := auth.uid();
  cur public.khata_data%rowtype;
  cnt integer := 0;
begin
  if uid is null then raise exception 'Not logged in'; end if;
  if jsonb_typeof(p_data->'customers') = 'array' then
    cnt := jsonb_array_length(p_data->'customers');
  end if;

  select * into cur from public.khata_data where user_id = uid for update;
  if not found then
    insert into public.khata_data(user_id, data, version) values (uid, p_data, 1);
    update public.profiles set shop_name = nullif(p_shop,''), customer_count = cnt where id = uid;
    return jsonb_build_object('ok', true, 'version', 1);
  end if;

  if coalesce(p_base,0) <> cur.version then
    return jsonb_build_object('ok', false, 'version', cur.version, 'data', cur.data);
  end if;

  update public.khata_data
     set data = p_data, version = cur.version + 1, updated_at = now()
   where user_id = uid;
  update public.profiles set shop_name = nullif(p_shop,''), customer_count = cnt where id = uid;
  return jsonb_build_object('ok', true, 'version', cur.version + 1);
end $$;

-- ---------- A9. devices RPCs -----------------------------------------
create or replace function public.device_ping(
  p_key text, p_name text, p_city text, p_country text, p_new boolean)
returns boolean language plpgsql security definer
set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then return true; end if;
  if p_new then
    insert into public.devices(user_id, device_key, name, city, country, last_seen)
    values (uid, p_key, p_name, p_city, p_country, now())
    on conflict (user_id, device_key)
    do update set name = excluded.name, city = excluded.city,
                  country = excluded.country, last_seen = now();
    return true;
  end if;
  update public.devices
     set last_seen = now(), name = coalesce(nullif(p_name,''), name),
         city = coalesce(nullif(p_city,''), city),
         country = coalesce(nullif(p_country,''), country)
   where user_id = uid and device_key = p_key;
  return found;     -- false => this device was removed from another device
end $$;

create or replace function public.list_devices()
returns table(device_key text, name text, city text, country text, last_seen timestamptz)
language sql stable security definer set search_path = public as $$
  select d.device_key, d.name, d.city, d.country, d.last_seen
  from public.devices d where d.user_id = auth.uid()
  order by d.last_seen desc;
$$;

create or replace function public.remove_device(p_key text)
returns void language sql security definer set search_path = public as $$
  delete from public.devices where user_id = auth.uid() and device_key = p_key;
$$;

create or replace function public.remove_other_devices(p_key text)
returns void language sql security definer set search_path = public as $$
  delete from public.devices where user_id = auth.uid() and device_key <> p_key;
$$;

-- ---------- A10. admin: plans ----------------------------------------
create or replace function public.admin_set_plan(p_uid uuid, p_plan text)
returns void language plpgsql security definer
set search_path = public as $$
declare base timestamptz;
begin
  if not public.is_admin() then raise exception 'Not allowed'; end if;
  select greatest(coalesce(plan_expires_at, now()), now()) into base
    from public.profiles where id = p_uid;
  if p_plan = 'monthly' then
    update public.profiles set plan = 'monthly', plan_expires_at = base + interval '30 days' where id = p_uid;
  elsif p_plan = 'yearly' then
    update public.profiles set plan = 'yearly', plan_expires_at = base + interval '365 days' where id = p_uid;
  elsif p_plan = 'none' then
    update public.profiles set plan = 'none', plan_expires_at = null where id = p_uid;
  else
    raise exception 'Unknown plan';
  end if;
end $$;

-- ---------- A11. ads RPCs --------------------------------------------
create or replace function public.list_ads()
returns table(id uuid, title text, detail text, link text, comment text,
              likes integer, reports integer, my_like boolean, my_report boolean,
              mine boolean, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select a.id, a.title, a.detail, a.link, a.comment, a.likes, a.reports,
         exists(select 1 from public.ad_votes v where v.ad_id=a.id and v.user_id=auth.uid() and v.kind='like'),
         exists(select 1 from public.ad_votes v where v.ad_id=a.id and v.user_id=auth.uid() and v.kind='report'),
         (a.user_id = auth.uid()), a.created_at
  from public.ads a
  where a.status = 'approved'
  order by (a.likes - a.reports * 3) desc, a.created_at desc;
$$;

create or replace function public.my_ads()
returns table(id uuid, title text, detail text, link text, comment text, status text,
              likes integer, reports integer, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select a.id, a.title, a.detail, a.link, a.comment, a.status, a.likes, a.reports, a.created_at
  from public.ads a where a.user_id = auth.uid()
  order by a.created_at desc;
$$;

create or replace function public.submit_ad(p_title text, p_detail text, p_link text, p_comment text)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare uid uuid := auth.uid(); st text := 'pending'; blob text; new_id uuid;
begin
  if uid is null then raise exception 'Login required'; end if;
  if coalesce(trim(p_title),'') = '' or coalesce(trim(p_link),'') = '' then
    raise exception 'Title and link are required';
  end if;
  if p_link !~* '^https?://[^\s]+$' then raise exception 'Link must start with http:// or https://'; end if;
  blob := lower(coalesce(p_title,'')||' '||coalesce(p_detail,'')||' '||coalesce(p_link,'')||' '||coalesce(p_comment,''));
  if blob ~ '(porn|xxx|xvideos|xnxx|xhamster|redtube|youporn|onlyfans|sex(cam|chat)|nude|adult(-|\s)?(site|video))' then
    st := 'rejected';
  end if;
  insert into public.ads(user_id, title, detail, link, comment, status)
  values (uid, left(trim(p_title),120), left(p_detail,1500), trim(p_link), left(p_comment,50), st)
  returning id into new_id;
  return jsonb_build_object('id', new_id, 'status', st);
end $$;

create or replace function public.vote_ad(p_ad uuid, p_kind text)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare uid uuid := auth.uid(); a public.ads%rowtype; had boolean;
begin
  if uid is null then raise exception 'Login required'; end if;
  if p_kind not in ('like','report') then raise exception 'Bad vote'; end if;
  select * into a from public.ads where id = p_ad and status = 'approved' for update;
  if not found then raise exception 'Ad not found'; end if;
  select exists(select 1 from public.ad_votes where ad_id=p_ad and user_id=uid and kind=p_kind) into had;
  if had then delete from public.ad_votes where ad_id=p_ad and user_id=uid and kind=p_kind;
  else insert into public.ad_votes(ad_id,user_id,kind) values (p_ad,uid,p_kind); end if;
  update public.ads set
    likes   = (select count(*) from public.ad_votes where ad_id=p_ad and kind='like'),
    reports = (select count(*) from public.ad_votes where ad_id=p_ad and kind='report')
  where id = p_ad returning * into a;
  if a.reports >= 30 then
    delete from public.ads where id = p_ad;
    return jsonb_build_object('deleted', true);
  end if;
  return jsonb_build_object('deleted', false, 'likes', a.likes, 'reports', a.reports,
    'my_like',   exists(select 1 from public.ad_votes where ad_id=p_ad and user_id=uid and kind='like'),
    'my_report', exists(select 1 from public.ad_votes where ad_id=p_ad and user_id=uid and kind='report'));
end $$;

create or replace function public.delete_my_ad(p_id uuid)
returns void language sql security definer set search_path = public as $$
  delete from public.ads where id = p_id and user_id = auth.uid();
$$;

create or replace function public.admin_list_ads(p_status text)
returns table(id uuid, title text, detail text, link text, comment text,
              likes integer, reports integer, created_at timestamptz, email text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Not allowed'; end if;
  return query
    select a.id, a.title, a.detail, a.link, a.comment, a.likes, a.reports, a.created_at, p.email
    from public.ads a left join public.profiles p on p.id = a.user_id
    where a.status = p_status
    order by a.created_at desc;
end $$;

create or replace function public.admin_review_ad(p_id uuid, p_approve boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Not allowed'; end if;
  update public.ads set status = case when p_approve then 'approved' else 'rejected' end where id = p_id;
end $$;

create or replace function public.admin_delete_ad(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Not allowed'; end if;
  delete from public.ads where id = p_id;
end $$;

-- To make yourself admin (run ONCE, put your own login email):
-- update public.profiles set is_admin = true where email = 'YOUR-ADMIN-EMAIL@gmail.com';


-- =====================================================================
-- PART B — NEW: CUSTOMER PORTAL  (no AI, no ads, plain SQL logic)
-- =====================================================================

-- ---------- B1. shops (published by Shop Owners) ---------------------
create table if not exists public.shops (
  owner_id     uuid primary key references auth.users(id) on delete cascade,
  name         text not null,
  logo_url     text,
  country      text,
  country_code text,
  city         text,
  address      text,
  phone        text,
  latitude     double precision check (latitude  between -90  and 90),
  longitude    double precision check (longitude between -180 and 180),
  open_time    text,                 -- 'HH:MM' (optional)
  close_time   text,                 -- 'HH:MM' (optional)
  utc_offset_min integer,            -- owner's UTC offset in minutes (for open/closed)
  is_active    boolean not null default true,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- ---------- B2. shop_products ----------------------------------------
create table if not exists public.shop_products (
  id         uuid primary key default gen_random_uuid(),
  shop_id    uuid not null references public.shops(owner_id) on delete cascade,
  source_id  text,                   -- id of the item inside the owner's My Khata inventory
  name       text not null,
  price      numeric(14,2) not null check (price >= 0),
  stock      integer not null default 0 check (stock >= 0),
  image_url  text,
  is_active  boolean not null default true,
  updated_at timestamptz not null default now(),
  unique (shop_id, source_id)
);
create index if not exists shop_products_shop_idx on public.shop_products(shop_id);
create index if not exists shop_products_name_idx on public.shop_products(lower(name));

-- ---------- B3. customers (portal accounts, own auth) ----------------
create table if not exists public.portal_counters (
  country_code text primary key,
  last_no      integer not null default 0
);

create table if not exists public.portal_customers (
  id            uuid primary key default gen_random_uuid(),
  customer_code text not null unique,          -- e.g. PK-000001 (country code + serial)
  name          text not null,
  phone         text not null unique,          -- digits only
  password_hash text not null,                 -- bcrypt
  country       text,
  country_code  text not null,
  city          text,
  failed_logins integer not null default 0,
  locked_until  timestamptz,
  created_at    timestamptz not null default now()
  -- NOTE: IP address is deliberately NOT stored.
);

create table if not exists public.portal_sessions (
  token_hash  text primary key,                -- sha256 of the token kept in the browser
  customer_id uuid not null references public.portal_customers(id) on delete cascade,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default (now() + interval '30 days')
);
create index if not exists portal_sessions_cust_idx on public.portal_sessions(customer_id);

-- ---------- B4. orders -----------------------------------------------
create sequence if not exists public.portal_order_seq;

create table if not exists public.portal_orders (
  id            uuid primary key default gen_random_uuid(),
  order_no      text not null unique,
  customer_id   uuid not null references public.portal_customers(id) on delete cascade,
  shop_id       uuid not null references public.shops(owner_id) on delete cascade,
  status        text not null default 'pending'
                check (status in ('pending','accepted','ready','completed','cancelled')),
  total         numeric(14,2) not null default 0,
  note          text,
  contact_name  text,
  contact_phone text,
  address       text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index if not exists portal_orders_shop_idx on public.portal_orders(shop_id, created_at desc);
create index if not exists portal_orders_cust_idx on public.portal_orders(customer_id, created_at desc);

create table if not exists public.portal_order_items (
  id         uuid primary key default gen_random_uuid(),
  order_id   uuid not null references public.portal_orders(id) on delete cascade,
  product_id uuid references public.shop_products(id) on delete set null,
  name       text not null,
  price      numeric(14,2) not null,
  qty        integer not null check (qty > 0),
  line_total numeric(14,2) not null
);
create index if not exists portal_order_items_order_idx on public.portal_order_items(order_id);

-- ---------- B5. RLS (customers get NO direct table access) -----------
alter table public.shops              enable row level security;
alter table public.shop_products      enable row level security;
alter table public.portal_counters    enable row level security;
alter table public.portal_customers   enable row level security;
alter table public.portal_sessions    enable row level security;
alter table public.portal_orders      enable row level security;
alter table public.portal_order_items enable row level security;

revoke all on public.portal_counters, public.portal_customers, public.portal_sessions from anon, authenticated;
revoke all on public.portal_orders, public.portal_order_items from anon;
revoke all on public.shops, public.shop_products from anon;

-- Shop owner can read / manage only their own shop, products, orders:
drop policy if exists shops_owner_all on public.shops;
create policy shops_owner_all on public.shops
  for all to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists products_owner_all on public.shop_products;
create policy products_owner_all on public.shop_products
  for all to authenticated using (shop_id = auth.uid()) with check (shop_id = auth.uid());

drop policy if exists orders_owner_select on public.portal_orders;
create policy orders_owner_select on public.portal_orders
  for select to authenticated using (shop_id = auth.uid());

drop policy if exists order_items_owner_select on public.portal_order_items;
create policy order_items_owner_select on public.portal_order_items
  for select to authenticated
  using (exists (select 1 from public.portal_orders o where o.id = order_id and o.shop_id = auth.uid()));

-- ---------- B6. internal helper: token -> customer id ----------------
create or replace function public._cust_from_token(p_token text)
returns uuid language plpgsql security definer
set search_path = public, extensions as $$
declare cid uuid;
begin
  if p_token is null or length(p_token) < 20 then raise exception 'Please login again'; end if;
  select s.customer_id into cid
    from public.portal_sessions s
   where s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
     and s.expires_at > now();
  if cid is null then raise exception 'Session expired. Please login again'; end if;
  return cid;
end $$;
revoke all on function public._cust_from_token(text) from public, anon, authenticated;

create or replace function public._new_session(p_cid uuid)
returns text language plpgsql security definer
set search_path = public, extensions as $$
declare raw text := encode(gen_random_bytes(32), 'hex');
begin
  delete from public.portal_sessions where customer_id = p_cid and expires_at < now();
  insert into public.portal_sessions(token_hash, customer_id)
  values (encode(digest(raw, 'sha256'), 'hex'), p_cid);
  return raw;
end $$;
revoke all on function public._new_session(uuid) from public, anon, authenticated;

-- ---------- B7. customer register / login / me / logout --------------
-- Customer ID = <COUNTRY CODE>-<6 digit serial per country>, e.g. PK-000001, IN-000001
create or replace function public.customer_register(
  p_name text, p_phone text, p_password text,
  p_country text, p_country_code text, p_city text)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare cc text; ph text; n integer; code text; cid uuid;
begin
  cc := upper(regexp_replace(coalesce(p_country_code,''), '[^A-Za-z]', '', 'g'));
  ph := regexp_replace(coalesce(p_phone,''), '[^0-9]', '', 'g');
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Please enter your name'; end if;
  if length(cc) <> 2 then raise exception 'Please select your country'; end if;
  if length(ph) < 7 or length(ph) > 15 then raise exception 'Enter a valid phone number'; end if;
  if length(coalesce(p_password,'')) < 6 then raise exception 'Password must be at least 6 characters'; end if;
  if exists (select 1 from public.portal_customers where phone = ph) then
    raise exception 'This phone number is already registered. Please login';
  end if;

  insert into public.portal_counters(country_code, last_no) values (cc, 1)
  on conflict (country_code) do update set last_no = public.portal_counters.last_no + 1
  returning last_no into n;
  code := cc || '-' || lpad(n::text, 6, '0');

  insert into public.portal_customers(customer_code, name, phone, password_hash, country, country_code, city)
  values (code, left(trim(p_name),80), ph, crypt(p_password, gen_salt('bf', 10)),
          left(p_country,80), cc, left(p_city,80))
  returning id into cid;

  return jsonb_build_object(
    'token', public._new_session(cid),
    'customer', jsonb_build_object('customer_code', code, 'name', left(trim(p_name),80),
                 'phone', ph, 'country', p_country, 'country_code', cc, 'city', p_city));
end $$;

create or replace function public.customer_login(p_login text, p_password text)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare c public.portal_customers%rowtype; q text;
begin
  q := trim(coalesce(p_login,''));
  select * into c from public.portal_customers
   where phone = regexp_replace(q, '[^0-9]', '', 'g') or customer_code = upper(q) limit 1;
  if not found then raise exception 'Wrong phone / Customer ID or password'; end if;
  if c.locked_until is not null and c.locked_until > now() then
    raise exception 'Too many wrong attempts. Try again in a few minutes';
  end if;
  if c.password_hash <> crypt(coalesce(p_password,''), c.password_hash) then
    update public.portal_customers
       set failed_logins = failed_logins + 1,
           locked_until = case when failed_logins + 1 >= 5 then now() + interval '10 minutes' else null end
     where id = c.id;
    raise exception 'Wrong phone / Customer ID or password';
  end if;
  update public.portal_customers set failed_logins = 0, locked_until = null where id = c.id;
  return jsonb_build_object(
    'token', public._new_session(c.id),
    'customer', jsonb_build_object('customer_code', c.customer_code, 'name', c.name,
                 'phone', c.phone, 'country', c.country, 'country_code', c.country_code, 'city', c.city));
end $$;

create or replace function public.customer_me(p_token text)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare c public.portal_customers%rowtype;
begin
  select * into c from public.portal_customers where id = public._cust_from_token(p_token);
  return jsonb_build_object('customer_code', c.customer_code, 'name', c.name, 'phone', c.phone,
                            'country', c.country, 'country_code', c.country_code, 'city', c.city);
end $$;

create or replace function public.customer_update_place(p_token text, p_country text, p_country_code text, p_city text)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  -- Customer ID never changes, even if the customer later changes city/country.
  update public.portal_customers
     set country = left(p_country,80), city = left(p_city,80)
   where id = public._cust_from_token(p_token);
end $$;

create or replace function public.customer_logout(p_token text)
returns void language sql security definer
set search_path = public, extensions as $$
  delete from public.portal_sessions where token_hash = encode(digest(p_token, 'sha256'), 'hex');
$$;

-- ---------- B8. public browsing (no login needed) --------------------
create or replace function public.portal_shops()
returns table(shop_id uuid, name text, logo_url text, country text, country_code text, city text,
              address text, phone text, latitude double precision, longitude double precision,
              open_time text, close_time text, utc_offset_min integer, product_count bigint)
language sql stable security definer set search_path = public as $$
  select s.owner_id, s.name, s.logo_url, s.country, s.country_code, s.city, s.address, s.phone,
         s.latitude, s.longitude, s.open_time, s.close_time, s.utc_offset_min,
         (select count(*) from public.shop_products p
           where p.shop_id = s.owner_id and p.is_active and p.stock > 0)
  from public.shops s
  where s.is_active
  limit 1000;
$$;

create or replace function public.portal_products(p_shop uuid)
returns table(id uuid, shop_id uuid, name text, price numeric, stock integer, image_url text)
language sql stable security definer set search_path = public as $$
  select p.id, p.shop_id, p.name, p.price, p.stock, p.image_url
  from public.shop_products p join public.shops s on s.owner_id = p.shop_id
  where p.shop_id = p_shop and p.is_active and s.is_active
  order by p.name;
$$;

create or replace function public.portal_catalog()
returns table(id uuid, shop_id uuid, name text, price numeric, stock integer, image_url text)
language sql stable security definer set search_path = public as $$
  select p.id, p.shop_id, p.name, p.price, p.stock, p.image_url
  from public.shop_products p join public.shops s on s.owner_id = p.shop_id
  where p.is_active and s.is_active
  order by p.name
  limit 10000;
$$;

-- ---------- B9. place orders: one order PER SHOP, price + stock checked on server
-- p_items = [{"product_id":"<uuid>","qty":2}, ...]  (items of many shops are allowed)
create or replace function public.place_orders(
  p_token text, p_items jsonb, p_note text, p_phone text, p_address text)
returns jsonb language plpgsql security definer
set search_path = public, extensions as $$
declare
  cid uuid := public._cust_from_token(p_token);
  cust public.portal_customers%rowtype;
  it jsonb; prod public.shop_products%rowtype; q integer;
  shop uuid; oid uuid; tot numeric; ono text; result jsonb := '[]'::jsonb;
  ids uuid[];
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Your cart is empty';
  end if;
  select * into cust from public.portal_customers where id = cid;

  -- lock products in a stable order (avoids deadlocks) and validate each line
  select array_agg(distinct (x->>'product_id')::uuid order by (x->>'product_id')::uuid) into ids
    from jsonb_array_elements(p_items) x;
  perform 1 from public.shop_products where id = any(ids) order by id for update;

  for shop in
    select distinct p.shop_id from public.shop_products p where p.id = any(ids) order by 1
  loop
    if not exists (select 1 from public.shops where owner_id = shop and is_active) then
      raise exception 'A shop in your cart is no longer available';
    end if;
    ono := 'ORD-' || lpad(nextval('public.portal_order_seq')::text, 7, '0');
    insert into public.portal_orders(order_no, customer_id, shop_id, note, contact_name, contact_phone, address)
    values (ono, cid, shop, left(p_note,300), cust.name,
            coalesce(nullif(regexp_replace(coalesce(p_phone,''),'[^0-9]','','g'),''), cust.phone),
            left(p_address,300))
    returning id into oid;
    tot := 0;

    for it in select * from jsonb_array_elements(p_items) loop
      select * into prod from public.shop_products where id = (it->>'product_id')::uuid;
      if prod.id is null or prod.shop_id <> shop then continue; end if;
      q := greatest(coalesce((it->>'qty')::integer, 0), 0);
      if q = 0 then continue; end if;
      if not prod.is_active then raise exception '"%" is not available', prod.name; end if;
      if prod.stock < q then raise exception 'Only % left of "%"', prod.stock, prod.name; end if;
      update public.shop_products set stock = stock - q, updated_at = now() where id = prod.id;
      insert into public.portal_order_items(order_id, product_id, name, price, qty, line_total)
      values (oid, prod.id, prod.name, prod.price, q, prod.price * q);
      tot := tot + prod.price * q;
    end loop;

    if tot = 0 then raise exception 'Invalid cart'; end if;
    update public.portal_orders set total = tot where id = oid;
    result := result || jsonb_build_object('order_id', oid, 'order_no', ono, 'shop_id', shop, 'total', tot);
  end loop;

  return result;
end $$;

-- ---------- B10. customer's own orders -------------------------------
create or replace function public.customer_orders(p_token text)
returns jsonb language plpgsql stable security definer
set search_path = public, extensions as $$
declare cid uuid := public._cust_from_token(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total,
      'created_at', o.created_at, 'shop_id', o.shop_id, 'shop_name', s.name, 'shop_phone', s.phone,
      'items', (select coalesce(jsonb_agg(jsonb_build_object('name', i.name, 'price', i.price,
                  'qty', i.qty, 'line_total', i.line_total)), '[]'::jsonb)
                from public.portal_order_items i where i.order_id = o.id)
    ) order by o.created_at desc)
    from public.portal_orders o join public.shops s on s.owner_id = o.shop_id
    where o.customer_id = cid), '[]'::jsonb);
end $$;

create or replace function public.customer_cancel_order(p_token text, p_order uuid)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare cid uuid := public._cust_from_token(p_token); o public.portal_orders%rowtype;
begin
  select * into o from public.portal_orders where id = p_order and customer_id = cid for update;
  if not found then raise exception 'Order not found'; end if;
  if o.status <> 'pending' then raise exception 'Only a pending order can be cancelled'; end if;
  update public.shop_products p set stock = p.stock + i.qty, updated_at = now()
    from public.portal_order_items i where i.order_id = o.id and i.product_id = p.id;
  update public.portal_orders set status = 'cancelled', updated_at = now() where id = o.id;
end $$;

-- ---------- B11. SHOP OWNER side (uses normal My Khata login) --------
create or replace function public.owner_save_shop(
  p_name text, p_logo text, p_country text, p_country_code text, p_city text, p_address text,
  p_phone text, p_lat double precision, p_lng double precision,
  p_open text, p_close text, p_utc_offset integer, p_active boolean)
returns void language plpgsql security definer
set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Login required'; end if;
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Shop name is required'; end if;
  insert into public.shops(owner_id, name, logo_url, country, country_code, city, address, phone,
                           latitude, longitude, open_time, close_time, utc_offset_min, is_active)
  values (uid, left(trim(p_name),80), p_logo, left(p_country,80), upper(left(p_country_code,2)),
          left(p_city,80), left(p_address,200), left(p_phone,20), p_lat, p_lng,
          nullif(p_open,''), nullif(p_close,''), p_utc_offset, coalesce(p_active,true))
  on conflict (owner_id) do update set
    name = excluded.name, logo_url = excluded.logo_url, country = excluded.country,
    country_code = excluded.country_code, city = excluded.city, address = excluded.address,
    phone = excluded.phone, latitude = excluded.latitude, longitude = excluded.longitude,
    open_time = excluded.open_time, close_time = excluded.close_time,
    utc_offset_min = excluded.utc_offset_min, is_active = excluded.is_active, updated_at = now();
end $$;

-- p_items = [{"source_id":"abc","name":"Sugar","price":150,"stock":12,"active":true}, ...]
create or replace function public.owner_sync_products(p_items jsonb)
returns integer language plpgsql security definer
set search_path = public as $$
declare uid uuid := auth.uid(); it jsonb; n integer := 0;
begin
  if uid is null then raise exception 'Login required'; end if;
  if not exists (select 1 from public.shops where owner_id = uid) then
    raise exception 'Save your shop details first';
  end if;
  for it in select * from jsonb_array_elements(coalesce(p_items,'[]'::jsonb)) loop
    insert into public.shop_products(shop_id, source_id, name, price, stock, is_active)
    values (uid, it->>'source_id', left(it->>'name',120),
            greatest(coalesce((it->>'price')::numeric,0),0),
            greatest(coalesce((it->>'stock')::integer,0),0),
            coalesce((it->>'active')::boolean, true))
    on conflict (shop_id, source_id) do update set
      name = excluded.name, price = excluded.price, stock = excluded.stock,
      is_active = excluded.is_active, updated_at = now();
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.owner_list_orders(p_status text default null)
returns jsonb language plpgsql stable security definer
set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Login required'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total, 'note', o.note,
      'created_at', o.created_at, 'customer_code', c.customer_code, 'customer_name', o.contact_name,
      'phone', o.contact_phone, 'address', o.address,
      'items', (select coalesce(jsonb_agg(jsonb_build_object('name', i.name, 'price', i.price,
                  'qty', i.qty, 'line_total', i.line_total)), '[]'::jsonb)
                from public.portal_order_items i where i.order_id = o.id)
    ) order by o.created_at desc)
    from public.portal_orders o join public.portal_customers c on c.id = o.customer_id
    where o.shop_id = uid and (p_status is null or p_status = '' or o.status = p_status)), '[]'::jsonb);
end $$;

create or replace function public.owner_set_order_status(p_order uuid, p_status text)
returns void language plpgsql security definer
set search_path = public as $$
declare uid uuid := auth.uid(); o public.portal_orders%rowtype;
begin
  if uid is null then raise exception 'Login required'; end if;
  if p_status not in ('accepted','ready','completed','cancelled') then raise exception 'Bad status'; end if;
  select * into o from public.portal_orders where id = p_order and shop_id = uid for update;
  if not found then raise exception 'Order not found'; end if;
  if o.status in ('completed','cancelled') then raise exception 'This order is already closed'; end if;
  if p_status = 'cancelled' then   -- put stock back
    update public.shop_products p set stock = p.stock + i.qty, updated_at = now()
      from public.portal_order_items i where i.order_id = o.id and i.product_id = p.id;
  end if;
  update public.portal_orders set status = p_status, updated_at = now() where id = o.id;
end $$;

-- ---------- B12. who may call what -----------------------------------
grant execute on function
  public.customer_register(text,text,text,text,text,text),
  public.customer_login(text,text),
  public.customer_me(text),
  public.customer_update_place(text,text,text,text),
  public.customer_logout(text),
  public.portal_shops(), public.portal_products(uuid), public.portal_catalog(),
  public.place_orders(text,jsonb,text,text,text),
  public.customer_orders(text),
  public.customer_cancel_order(text,uuid)
to anon, authenticated;

grant execute on function
  public.owner_save_shop(text,text,text,text,text,text,text,double precision,double precision,text,text,integer,boolean),
  public.owner_sync_products(jsonb),
  public.owner_list_orders(text),
  public.owner_set_order_status(uuid,text)
to authenticated;

revoke execute on function
  public.owner_save_shop(text,text,text,text,text,text,text,double precision,double precision,text,text,integer,boolean),
  public.owner_sync_products(jsonb),
  public.owner_list_orders(text),
  public.owner_set_order_status(uuid,text)
from anon;

-- =========================== END OF FILE =============================
