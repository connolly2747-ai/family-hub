-- Repeating tasks.
-- A repeating task is a "series" row in public.tasks (repeat_days set, parent_id null) plus its assignees. It never
-- shows up as a to-do itself. On each chosen weekday, at repeat_time (family time zone), spawn_repeating_tasks()
-- copies it into an ordinary task due that day (parent_id = the series). Inserting that copy's assignees fires the
-- normal task trigger, which sends the notification. A unique index on (parent_id, due_date) means a day can never
-- be created twice, however often the spawner runs.
-- "shared": when one assignee marks it done, it's done for everyone (e.g. "bring in the mail" needs one person).

alter table public.tasks
  add column if not exists repeat_days  smallint[],
  add column if not exists repeat_time  time,
  add column if not exists repeat_until date,
  add column if not exists parent_id    uuid references public.tasks(id) on delete set null,
  add column if not exists shared       boolean not null default false,
  add column if not exists paused       boolean not null default false;

alter table public.tasks drop constraint if exists tasks_repeat_days_check;
alter table public.tasks add constraint tasks_repeat_days_check check (
  repeat_days is null or (cardinality(repeat_days) between 1 and 7 and repeat_days <@ array[0,1,2,3,4,5,6]::smallint[]));
alter table public.tasks drop constraint if exists tasks_series_not_child;
alter table public.tasks add constraint tasks_series_not_child check (repeat_days is null or parent_id is null);

create unique index if not exists tasks_parent_due_uniq on public.tasks (parent_id, due_date) where parent_id is not null;

alter table public.task_assignees add column if not exists done_by text references public.members(id);

-- "every day" / "weekdays" / "weekends" / "Mon, Wed, Fri"
create or replace function public.repeat_days_text(p_days smallint[])
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_days is null then null
    when cardinality(p_days) = 7 then 'every day'
    when p_days @> array[1,2,3,4,5]::smallint[] and cardinality(p_days) = 5 then 'weekdays'
    when p_days @> array[0,6]::smallint[] and cardinality(p_days) = 2 then 'weekends'
    else 'every ' || (select string_agg((array['Sun','Mon','Tue','Wed','Thu','Fri','Sat'])[d + 1], ', ' order by d)
                      from (select distinct unnest(p_days) as d) x)
  end
$$;

-- Creates today's copy of every repeating task that is due now. Safe to run any number of times.
create or replace function public.spawn_repeating_tasks()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare lt timestamp := now() at time zone public.family_tz(); d date := lt::date; s record; nid uuid; n integer := 0;
begin
  for s in
    select t.* from public.tasks t
    where t.repeat_days is not null and t.parent_id is null and not t.paused
      and extract(dow from d)::smallint = any (t.repeat_days)
      and coalesce(t.repeat_time, time '08:00') <= lt::time
      and (t.repeat_until is null or d <= t.repeat_until)
      and exists (select 1 from public.task_assignees a where a.task_id = t.id)
  loop
    nid := gen_random_uuid();
    insert into public.tasks (id, title, details, assigned_by, priority, due_date, parent_id, shared)
    values (nid, s.title, s.details, s.assigned_by, s.priority, d, s.id, s.shared)
    on conflict (parent_id, due_date) where parent_id is not null do nothing;
    if found then
      insert into public.task_assignees (task_id, member_id) select nid, a.member_id from public.task_assignees a where a.task_id = s.id;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public.spawn_repeating_tasks() from public, anon;
grant execute on function public.spawn_repeating_tasks() to authenticated;  -- the app calls it right after saving a series

-- For the Vercel cron backup: same shared secret as /api/push.
create or replace function public.run_repeating_tasks(p_secret text)
returns integer
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_secret is null or p_secret is distinct from (select value from public.app_secrets where name = 'push_secret') then return null; end if;
  return public.spawn_repeating_tasks();
end $$;
revoke all on function public.run_repeating_tasks(text) from public, authenticated;
grant execute on function public.run_repeating_tasks(text) to anon;

-- Task notifications, now aware of series, daily copies and shared completion.
create or replace function public.trg_task_assignee()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare t record; who text; sched text;
begin
  select * into t from public.tasks where id = new.task_id;
  if t is null then return new; end if;
  who := public.mname(new.member_id);
  if tg_op = 'INSERT' then
    if new.member_id <> t.assigned_by then
      if t.repeat_days is not null then
        sched := public.repeat_days_text(t.repeat_days) || ' at ' || to_char(coalesce(t.repeat_time, time '08:00'), 'FMHH12:MI AM')
                 || coalesce(' until ' || to_char(t.repeat_until, 'Mon FMDD'), '');
        perform public.notify(new.member_id, 'task', public.mname(t.assigned_by) || ' set up a repeating task for you',
                              t.title || ' · ' || sched || '. You''ll get a reminder each time.', 'tasks');
      elsif t.parent_id is not null then
        perform public.notify(new.member_id, 'task', 'Today: ' || t.title,
                              'Repeating task from ' || public.mname(t.assigned_by)
                              || case when t.shared then ' · whoever does it, tap Done so everyone knows' else '' end, 'tasks');
      else
        perform public.notify(new.member_id, 'task', 'New task from ' || public.mname(t.assigned_by), t.title || coalesce(' · due ' || to_char(t.due_date, 'Mon FMDD'), '') || ' · ' || t.priority || ' priority', 'tasks');
      end if;
    end if;
  else
    -- Shared tasks: one person finishing finishes it for everyone (and undoing it undoes what they finished).
    if t.shared and pg_trigger_depth() = 1 and new.status is distinct from old.status then
      if new.status = 'done' then
        update public.task_assignees set status = 'done', done_at = now(), done_by = new.member_id
        where task_id = t.id and member_id <> new.member_id and status <> 'done';
      elsif old.status = 'done' then
        update public.task_assignees set status = 'seen', done_at = null, done_by = null
        where task_id = t.id and member_id <> new.member_id and status = 'done' and done_by = new.member_id;
      end if;
    end if;
    if pg_trigger_depth() > 1 then return new; end if;  -- the copies above don't notify again
    if new.ext_status is distinct from old.ext_status and new.member_id <> t.assigned_by then
      if new.ext_status = 'pending' then
        perform public.notify(t.assigned_by, 'extension', who || ' asks for more time', t.title || ' → ' || to_char(new.ext_date, 'Mon FMDD') || coalesce(' · "' || new.ext_note || '"', ''), 'tasks_assigned');
      elsif new.ext_status in ('approved','declined') then
        perform public.notify(new.member_id, 'extension', public.mname(t.assigned_by) || case when new.ext_status = 'approved' then ' moved your deadline' else ' kept the original deadline' end, t.title || case when new.ext_status = 'approved' then ' → ' || to_char(new.due_override, 'Mon FMDD') else '' end, 'tasks');
      end if;
    end if;
    if new.status is distinct from old.status and new.member_id <> t.assigned_by then
      if new.status = 'seen' then perform public.notify(t.assigned_by, 'task_seen', who || ' saw your task', t.title, 'tasks_assigned');
      elsif new.status = 'done' then perform public.notify(t.assigned_by, 'task_done', who || ' finished a task', t.title, 'tasks_assigned'); end if;
    end if;
  end if;
  return new;
end $$;

-- Atomic task creation, now with the repeat fields. (The old 7-argument version stays for any open, older app tabs.)
create or replace function public.create_task(
  p_id uuid, p_title text, p_details text, p_assigned_by text, p_priority text, p_due_date date, p_assignees text[],
  p_repeat_days smallint[], p_repeat_time time, p_repeat_until date, p_shared boolean)
returns uuid
language plpgsql
security invoker
set search_path = public
as $$
declare who text[];
begin
  select coalesce(array_agg(distinct x), '{}') into who from unnest(coalesce(p_assignees, '{}')) x where x is not null and x <> '';
  if cardinality(who) = 0 then
    raise exception 'A task needs at least one person assigned' using errcode = '23514';
  end if;
  insert into public.tasks (id, title, details, assigned_by, priority, due_date, repeat_days, repeat_time, repeat_until, shared)
  values (p_id, p_title, nullif(btrim(p_details), ''), p_assigned_by, coalesce(p_priority, 'medium'),
          case when p_repeat_days is null then p_due_date end,
          p_repeat_days, case when p_repeat_days is not null then coalesce(p_repeat_time, time '08:00') end,
          case when p_repeat_days is not null then p_repeat_until end, coalesce(p_shared, false))
  on conflict (id) do nothing;
  if not found then return p_id; end if;
  insert into public.task_assignees (task_id, member_id) select p_id, unnest(who);
  return p_id;
end $$;
revoke all on function public.create_task(uuid, text, text, text, text, date, text[], smallint[], time, date, boolean) from public, anon;
grant execute on function public.create_task(uuid, text, text, text, text, date, text[], smallint[], time, date, boolean) to authenticated;

-- Run the spawner every 10 minutes and the day-before event reminders hourly (they previously ran only once a day,
-- from the Vercel cron, so events added in the evening could miss their reminder).
create extension if not exists pg_cron;
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname in ('family-hub-repeating-tasks', 'family-hub-event-reminders');
  perform cron.schedule('family-hub-repeating-tasks', '*/10 * * * *', 'select public.spawn_repeating_tasks()');
  perform cron.schedule('family-hub-event-reminders', '5 * * * *', 'select public.send_due_reminders()');
end $$;
