-- QuizBeat schema: custom username + PIN login, all access through RPC functions.
-- Tables have RLS on with no policies, so the public (anon) key cannot read them directly.

create extension if not exists pgcrypto with schema extensions;

create table public.app_users (
  id uuid primary key default gen_random_uuid(),
  username text not null unique check (username ~ '^[a-z0-9._-]{3,32}$'),
  display_name text not null,
  role text not null check (role in ('admin','teacher','student')),
  class_name text,
  pin_hash text not null,
  active boolean not null default true,
  created_by uuid references public.app_users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.sessions (
  token uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.app_users(id) on delete cascade,
  expires_at timestamptz not null default now() + interval '12 hours'
);

create table public.quizzes (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.app_users(id) on delete cascade,
  title text not null,
  description text not null default '',
  class_name text not null default 'All',
  published boolean not null default false,
  max_attempts int not null default 3 check (max_attempts between 1 and 20),
  show_answers boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.questions (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references public.quizzes(id) on delete cascade,
  position int not null,
  text text not null,
  choices jsonb not null check (jsonb_typeof(choices) = 'array' and jsonb_array_length(choices) between 2 and 4),
  correct int not null check (correct between 0 and 3),
  time_limit int not null default 20 check (time_limit between 5 and 120),
  points int not null default 1000 check (points in (0, 1000, 2000))
);

create table public.attempts (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references public.quizzes(id) on delete cascade,
  student_id uuid not null references public.app_users(id) on delete cascade,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  score int not null default 0,
  correct_count int not null default 0,
  total int not null default 0,
  streak int not null default 0
);

create table public.answers (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid not null references public.attempts(id) on delete cascade,
  question_id uuid not null references public.questions(id) on delete cascade,
  choice int,
  is_correct boolean not null,
  time_ms int not null,
  points int not null,
  answered_at timestamptz not null default now(),
  unique (attempt_id, question_id)
);

create index on public.questions (quiz_id, position);
create index on public.attempts (quiz_id);
create index on public.attempts (student_id);
create index on public.answers (attempt_id);
create index on public.sessions (user_id);
create index on public.quizzes (owner_id);

alter table public.app_users enable row level security;
alter table public.sessions  enable row level security;
alter table public.quizzes   enable row level security;
alter table public.questions enable row level security;
alter table public.attempts  enable row level security;
alter table public.answers   enable row level security;

-- ---------- helpers (not callable by the public) ----------

create or replace function public.qb_user(p_token uuid, p_roles text[] default null)
returns public.app_users language plpgsql security definer set search_path = public, extensions as $$
declare u public.app_users;
begin
  select a.* into u from public.sessions s join public.app_users a on a.id = s.user_id
   where s.token = p_token and s.expires_at > now() and a.active;
  if u.id is null then raise exception 'Please log in again' using errcode = '28000'; end if;
  if p_roles is not null and not (u.role = any(p_roles)) then
    raise exception 'Not allowed for your role' using errcode = '42501';
  end if;
  return u;
end $$;

create or replace function public.qb_user_json(u public.app_users)
returns jsonb language sql immutable as $$
  select jsonb_build_object('id', u.id, 'username', u.username, 'display_name', u.display_name,
                            'role', u.role, 'class_name', u.class_name)
$$;

create or replace function public.qb_can_manage_quiz(u public.app_users, p_quiz uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select u.role = 'admin' or exists (select 1 from public.quizzes q where q.id = p_quiz and q.owner_id = u.id)
$$;

-- ---------- auth ----------

create or replace function public.qb_login(p_username text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare u public.app_users; t uuid;
begin
  select * into u from public.app_users where username = lower(trim(p_username)) and active;
  if u.id is null or u.pin_hash <> crypt(p_pin, u.pin_hash) then
    perform pg_sleep(0.4);
    raise exception 'Wrong username or PIN' using errcode = '28000';
  end if;
  delete from public.sessions where expires_at < now();
  insert into public.sessions (user_id) values (u.id) returning token into t;
  return jsonb_build_object('token', t, 'user', public.qb_user_json(u));
end $$;

create or replace function public.qb_me(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin return public.qb_user_json(public.qb_user(p_token)); end $$;

create or replace function public.qb_logout(p_token uuid)
returns void language sql security definer set search_path = public as $$
  delete from public.sessions where token = p_token
$$;

-- ---------- people ----------

create or replace function public.qb_create_user(p_token uuid, p_username text, p_display text,
  p_role text, p_class text, p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']); n public.app_users;
begin
  if u.role = 'teacher' and p_role <> 'student' then raise exception 'Teachers can only add students'; end if;
  if length(coalesce(p_pin,'')) < 4 then raise exception 'PIN must be at least 4 characters'; end if;
  if exists (select 1 from public.app_users where username = lower(trim(p_username))) then
    raise exception 'Username % is taken', lower(trim(p_username));
  end if;
  insert into public.app_users (username, display_name, role, class_name, pin_hash, created_by)
  values (lower(trim(p_username)), trim(p_display), p_role, nullif(trim(coalesce(p_class,'')),''),
          crypt(p_pin, gen_salt('bf', 8)), u.id)
  returning * into n;
  return public.qb_user_json(n);
end $$;

create or replace function public.qb_list_users(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  return coalesce((select jsonb_agg(public.qb_user_json(a) || jsonb_build_object('active', a.active)
                   order by a.role, a.class_name, a.display_name)
    from public.app_users a
    where u.role = 'admin' or a.role = 'student'), '[]'::jsonb);
end $$;

create or replace function public.qb_reset_pin(p_token uuid, p_user uuid, p_pin text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']); t public.app_users;
begin
  select * into t from public.app_users where id = p_user;
  if t.id is null then raise exception 'User not found'; end if;
  if u.role = 'teacher' and t.role <> 'student' then raise exception 'Teachers can only reset student PINs'; end if;
  if length(coalesce(p_pin,'')) < 4 then raise exception 'PIN must be at least 4 characters'; end if;
  update public.app_users set pin_hash = crypt(p_pin, gen_salt('bf', 8)) where id = p_user;
  delete from public.sessions where user_id = p_user;
end $$;

create or replace function public.qb_set_active(p_token uuid, p_user uuid, p_active boolean)
returns void language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin']);
begin
  if p_user = u.id then raise exception 'You cannot disable yourself'; end if;
  update public.app_users set active = p_active where id = p_user;
  delete from public.sessions where user_id = p_user and not p_active;
end $$;

-- ---------- quizzes (teacher) ----------

create or replace function public.qb_list_quizzes(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', q.id, 'title', q.title, 'description', q.description, 'class_name', q.class_name,
      'published', q.published, 'max_attempts', q.max_attempts, 'show_answers', q.show_answers,
      'owner', o.display_name, 'mine', q.owner_id = u.id, 'updated_at', q.updated_at,
      'question_count', (select count(*) from public.questions x where x.quiz_id = q.id),
      'attempt_count', (select count(*) from public.attempts a where a.quiz_id = q.id and a.finished_at is not null),
      'avg_pct', (select round(avg(100.0 * a.correct_count / nullif(a.total,0))) from public.attempts a
                   where a.quiz_id = q.id and a.finished_at is not null))
    order by q.updated_at desc)
    from public.quizzes q join public.app_users o on o.id = q.owner_id
    where u.role = 'admin' or q.owner_id = u.id), '[]'::jsonb);
end $$;

create or replace function public.qb_get_quiz(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  return (select to_jsonb(q) || jsonb_build_object('questions', coalesce((
      select jsonb_agg(jsonb_build_object('id', x.id, 'text', x.text, 'choices', x.choices, 'correct', x.correct,
             'time_limit', x.time_limit, 'points', x.points) order by x.position)
      from public.questions x where x.quiz_id = q.id), '[]'::jsonb))
    from public.quizzes q where q.id = p_quiz);
end $$;

-- p_quiz: {id?, title, description, class_name, published, max_attempts, show_answers,
--          questions:[{id?, text, choices[], correct, time_limit, points}]}
create or replace function public.qb_save_quiz(p_token uuid, p_quiz jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
  qid uuid := nullif(p_quiz->>'id','')::uuid; q jsonb; i int := 0; keep uuid[] := '{}'; xid uuid;
begin
  if coalesce(trim(p_quiz->>'title'),'') = '' then raise exception 'Give the quiz a title'; end if;
  if jsonb_array_length(coalesce(p_quiz->'questions','[]')) = 0 then raise exception 'Add at least one question'; end if;
  if qid is null then
    insert into public.quizzes (owner_id, title) values (u.id, 'x') returning id into qid;
  elsif not public.qb_can_manage_quiz(u, qid) then raise exception 'Not your quiz';
  end if;
  update public.quizzes set
    title = trim(p_quiz->>'title'),
    description = coalesce(p_quiz->>'description',''),
    class_name = coalesce(nullif(trim(p_quiz->>'class_name'),''),'All'),
    published = coalesce((p_quiz->>'published')::boolean, false),
    max_attempts = coalesce((p_quiz->>'max_attempts')::int, 3),
    show_answers = coalesce((p_quiz->>'show_answers')::boolean, true),
    updated_at = now()
  where id = qid;
  for q in select * from jsonb_array_elements(p_quiz->'questions') loop
    i := i + 1;
    if coalesce(trim(q->>'text'),'') = '' then raise exception 'Question % has no text', i; end if;
    if (q->>'correct')::int >= jsonb_array_length(q->'choices') then raise exception 'Question % has no correct answer', i; end if;
    xid := nullif(q->>'id','')::uuid;
    if xid is not null and exists (select 1 from public.questions where id = xid and quiz_id = qid) then
      update public.questions set position = i, text = trim(q->>'text'), choices = q->'choices',
        correct = (q->>'correct')::int, time_limit = coalesce((q->>'time_limit')::int, 20),
        points = coalesce((q->>'points')::int, 1000) where id = xid;
    else
      insert into public.questions (quiz_id, position, text, choices, correct, time_limit, points)
      values (qid, i, trim(q->>'text'), q->'choices', (q->>'correct')::int,
              coalesce((q->>'time_limit')::int, 20), coalesce((q->>'points')::int, 1000))
      returning id into xid;
    end if;
    keep := keep || xid;
  end loop;
  delete from public.questions where quiz_id = qid and not (id = any(keep));
  return qid;
end $$;

create or replace function public.qb_delete_quiz(p_token uuid, p_quiz uuid)
returns void language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  delete from public.quizzes where id = p_quiz;
end $$;

create or replace function public.qb_quiz_results(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']); qz public.quizzes;
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  select * into qz from public.quizzes where id = p_quiz;
  return jsonb_build_object(
    'quiz', jsonb_build_object('id', qz.id, 'title', qz.title, 'class_name', qz.class_name),
    'attempts', coalesce((select jsonb_agg(jsonb_build_object(
        'id', a.id, 'student', s.display_name, 'username', s.username, 'class_name', s.class_name,
        'score', a.score, 'correct', a.correct_count, 'total', a.total,
        'started_at', a.started_at, 'finished_at', a.finished_at,
        'seconds', round(extract(epoch from (coalesce(a.finished_at, now()) - a.started_at))))
        order by a.score desc, a.finished_at)
      from public.attempts a join public.app_users s on s.id = a.student_id where a.quiz_id = p_quiz and s.role = 'student'), '[]'::jsonb),
    'questions', coalesce((select jsonb_agg(jsonb_build_object(
        'id', x.id, 'text', x.text, 'choices', x.choices, 'correct', x.correct,
        'answered', (select count(*) from public.answers n where n.question_id = x.id),
        'right', (select count(*) from public.answers n where n.question_id = x.id and n.is_correct),
        'picks', (select coalesce(jsonb_agg(c), '[]'::jsonb) from (
            select (select count(*) from public.answers n where n.question_id = x.id and n.choice = g) c
            from generate_series(0, jsonb_array_length(x.choices) - 1) g order by g) z),
        'avg_ms', (select round(avg(n.time_ms)) from public.answers n where n.question_id = x.id))
        order by x.position)
      from public.questions x where x.quiz_id = p_quiz), '[]'::jsonb),
    'not_started', coalesce((select jsonb_agg(s.display_name order by s.display_name) from public.app_users s
       where s.role = 'student' and s.active and (qz.class_name = 'All' or s.class_name = qz.class_name)
         and not exists (select 1 from public.attempts a where a.quiz_id = p_quiz and a.student_id = s.id
                         and a.finished_at is not null)), '[]'::jsonb));
end $$;

-- ---------- playing (student) ----------

create or replace function public.qb_student_quizzes(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['student','teacher','admin']);
begin
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', q.id, 'title', q.title, 'description', q.description, 'teacher', o.display_name,
      'max_attempts', q.max_attempts,
      'question_count', (select count(*) from public.questions x where x.quiz_id = q.id),
      'attempts_used', (select count(*) from public.attempts a where a.quiz_id = q.id and a.student_id = u.id),
      'best_score', (select max(a.score) from public.attempts a where a.quiz_id = q.id and a.student_id = u.id
                     and a.finished_at is not null))
    order by q.updated_at desc)
    from public.quizzes q join public.app_users o on o.id = q.owner_id
    where q.published and (q.class_name = 'All' or q.class_name = u.class_name or u.role <> 'student')), '[]'::jsonb);
end $$;

create or replace function public.qb_start_attempt(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['student','teacher','admin']);
  qz public.quizzes; aid uuid; used int;
begin
  select * into qz from public.quizzes where id = p_quiz and published;
  if qz.id is null then raise exception 'Quiz not available'; end if;
  if u.role = 'student' and qz.class_name <> 'All' and qz.class_name is distinct from u.class_name then
    raise exception 'This quiz is not for your class';
  end if;
  select count(*) into used from public.attempts where quiz_id = p_quiz and student_id = u.id;
  if u.role = 'student' and used >= qz.max_attempts then raise exception 'No attempts left for this quiz'; end if;
  insert into public.attempts (quiz_id, student_id, total)
  values (p_quiz, u.id, (select count(*) from public.questions where quiz_id = p_quiz)) returning id into aid;
  -- correct answers are NOT sent to the device
  return jsonb_build_object('attempt_id', aid, 'title', qz.title, 'questions', (
    select jsonb_agg(jsonb_build_object('id', x.id, 'text', x.text, 'choices', x.choices,
           'time_limit', x.time_limit, 'points', x.points) order by x.position)
    from public.questions x where x.quiz_id = p_quiz));
end $$;

create or replace function public.qb_answer(p_token uuid, p_attempt uuid, p_question uuid, p_choice int, p_time_ms int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token); a public.attempts; x public.questions;
  ok boolean; pts int := 0; t int; st int; bonus int := 0; show boolean;
begin
  select * into a from public.attempts where id = p_attempt and student_id = u.id for update;
  if a.id is null or a.finished_at is not null then raise exception 'This attempt is closed'; end if;
  select * into x from public.questions where id = p_question and quiz_id = a.quiz_id;
  if x.id is null then raise exception 'Unknown question'; end if;
  if exists (select 1 from public.answers where attempt_id = a.id and question_id = x.id) then
    raise exception 'Already answered';
  end if;
  t := greatest(0, least(coalesce(p_time_ms, x.time_limit * 1000), x.time_limit * 1000));
  ok := p_choice is not null and p_choice = x.correct;
  if ok then
    st := a.streak + 1;
    pts := round(x.points * (0.5 + 0.5 * (1 - t::numeric / (x.time_limit * 1000))));
    if x.points > 0 then bonus := least(st - 1, 5) * 100; end if;
    pts := pts + bonus;
  else
    st := 0;
  end if;
  insert into public.answers (attempt_id, question_id, choice, is_correct, time_ms, points)
  values (a.id, x.id, p_choice, ok, t, pts);
  update public.attempts set score = score + pts, correct_count = correct_count + ok::int, streak = st
   where id = a.id returning * into a;
  select show_answers into show from public.quizzes where id = a.quiz_id;
  return jsonb_build_object('correct', ok, 'correct_choice', case when show or ok then x.correct end,
    'points', pts, 'bonus', bonus, 'streak', st, 'score', a.score);
end $$;

create or replace function public.qb_finish_attempt(p_token uuid, p_attempt uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token); a public.attempts; rnk int; cnt int;
begin
  update public.attempts set finished_at = coalesce(finished_at, now())
   where id = p_attempt and student_id = u.id returning * into a;
  if a.id is null then raise exception 'Attempt not found'; end if;
  select count(*) + 1 into rnk from (select student_id, max(score) s from public.attempts
     where quiz_id = a.quiz_id and finished_at is not null and student_id <> u.id group by student_id) b
   where b.s > a.score;
  select count(distinct student_id) into cnt from public.attempts where quiz_id = a.quiz_id and finished_at is not null;
  return jsonb_build_object('score', a.score, 'correct', a.correct_count, 'total', a.total, 'rank', rnk, 'players', cnt);
end $$;

-- ---------- permissions: only the qb_* entry points are callable from the browser ----------

revoke all on all tables in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.qb_login(text, text), public.qb_me(uuid), public.qb_logout(uuid),
  public.qb_create_user(uuid, text, text, text, text, text), public.qb_list_users(uuid),
  public.qb_reset_pin(uuid, uuid, text), public.qb_set_active(uuid, uuid, boolean),
  public.qb_list_quizzes(uuid), public.qb_get_quiz(uuid, uuid), public.qb_save_quiz(uuid, jsonb),
  public.qb_delete_quiz(uuid, uuid), public.qb_quiz_results(uuid, uuid),
  public.qb_student_quizzes(uuid), public.qb_start_attempt(uuid, uuid),
  public.qb_answer(uuid, uuid, uuid, int, int), public.qb_finish_attempt(uuid, uuid)
to anon, authenticated;
