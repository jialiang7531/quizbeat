alter table public.quizzes add column if not exists unlimited_tries boolean not null default false;

create or replace function public.qb_set_quiz_tries(p_token uuid, p_quiz uuid, p_unlimited boolean)
returns void language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  update public.quizzes set unlimited_tries = coalesce(p_unlimited, false) where id = p_quiz;
end $$;

create or replace function public.qb_guest_join(p_name text, p_class text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare n text := regexp_replace(trim(coalesce(p_name,'')), '\s+', ' ', 'g');
  c text := upper(regexp_replace(trim(coalesce(p_class,'')), '\s+', ' ', 'g')); u public.app_users; t uuid;
begin
  if length(n) < 2 or length(n) > 80 then raise exception 'Please type your full name'; end if;
  if length(c) < 1 or length(c) > 20 then raise exception 'Please type your class'; end if;
  select * into u from public.app_users
   where role = 'student' and active and username like 'g.%' and lower(display_name) = lower(n) and class_name = c
   order by created_at limit 1;
  if u.id is null then
    insert into public.app_users (username, display_name, role, class_name, pin_hash)
    values ('g.' || substr(md5(gen_random_uuid()::text), 1, 12), n, 'student', c, crypt(gen_random_uuid()::text, gen_salt('bf', 4)))
    returning * into u;
  end if;
  insert into public.sessions (user_id, expires_at) values (u.id, now() + interval '6 hours') returning token into t;
  return jsonb_build_object('token', t, 'user', public.qb_user_json(u));
end $$;

create or replace function public.qb_start_attempt(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['student','teacher','admin']);
  qz public.quizzes; a public.attempts; used int; secs_left int;
begin
  select * into qz from public.quizzes where id = p_quiz and published;
  if qz.id is null then raise exception 'Quiz not available'; end if;
  if u.role = 'student' and qz.class_name <> 'All' and qz.class_name is distinct from u.class_name then
    raise exception 'This quiz is not for your class';
  end if;
  select * into a from public.attempts where quiz_id = p_quiz and student_id = u.id and finished_at is null
    order by started_at desc limit 1;
  update public.attempts set finished_at = now()
   where quiz_id = p_quiz and student_id = u.id and finished_at is null
     and (id <> coalesce(a.id, '00000000-0000-0000-0000-000000000000'::uuid)
          or (qz.quiz_minutes > 0 and now() > started_at + make_interval(mins => qz.quiz_minutes))
          or not exists (select 1 from public.questions x where x.quiz_id = p_quiz
                          and not exists (select 1 from public.answers n where n.attempt_id = attempts.id and n.question_id = x.id)));
  if a.id is not null and exists (select 1 from public.attempts where id = a.id and finished_at is null) then
    null;
  else
    select count(*) into used from public.attempts where quiz_id = p_quiz and student_id = u.id;
    if u.role = 'student' and not qz.unlimited_tries and used >= qz.max_attempts then raise exception 'No tries left for this quiz'; end if;
    insert into public.attempts (quiz_id, student_id, total)
    values (p_quiz, u.id, (select count(*) from public.questions where quiz_id = p_quiz)) returning * into a;
  end if;
  secs_left := case when qz.quiz_minutes > 0
    then greatest(0, extract(epoch from (a.started_at + make_interval(mins => qz.quiz_minutes) - now()))::int) end;
  return jsonb_build_object('attempt_id', a.id, 'title', qz.title, 'quiz_minutes', qz.quiz_minutes,
    'seconds_left', secs_left, 'score', a.score, 'streak', a.streak,
    'answered', (select count(*) from public.answers n where n.attempt_id = a.id),
    'total', (select count(*) from public.questions where quiz_id = p_quiz),
    'questions', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'text', x.text, 'choices', x.choices,
           'time_limit', x.time_limit, 'points', x.points) order by x.position)
      from public.questions x where x.quiz_id = p_quiz
       and not exists (select 1 from public.answers n where n.attempt_id = a.id and n.question_id = x.id)), '[]'::jsonb));
end $$;

create or replace function public.qb_student_quizzes(p_token uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['student','teacher','admin']);
begin
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', q.id, 'title', q.title, 'description', q.description, 'teacher', o.display_name,
      'max_attempts', q.max_attempts, 'unlimited_tries', q.unlimited_tries, 'quiz_minutes', q.quiz_minutes,
      'question_count', (select count(*) from public.questions x where x.quiz_id = q.id),
      'attempts_used', (select count(*) from public.attempts a where a.quiz_id = q.id and a.student_id = u.id),
      'in_progress', exists (select 1 from public.attempts a where a.quiz_id = q.id and a.student_id = u.id and a.finished_at is null
                              and (q.quiz_minutes = 0 or now() < a.started_at + make_interval(mins => q.quiz_minutes))),
      'best_score', (select max(a.score) from public.attempts a where a.quiz_id = q.id and a.student_id = u.id
                     and a.finished_at is not null))
    order by q.updated_at desc)
    from public.quizzes q join public.app_users o on o.id = q.owner_id
    where q.published and o.active and (q.class_name = 'All' or q.class_name = u.class_name or u.role <> 'student')), '[]'::jsonb);
end $$;

revoke execute on function public.qb_set_quiz_tries(uuid, uuid, boolean) from public;
revoke execute on function public.qb_guest_join(text, text) from public;
grant execute on function public.qb_set_quiz_tries(uuid, uuid, boolean), public.qb_guest_join(text, text) to anon, authenticated;

insert into public.app_users (username, display_name, role, pin_hash)
select 'tan', 'Teacher Tan', 'teacher', extensions.crypt('tan123', extensions.gen_salt('bf', 8))
where not exists (select 1 from public.app_users where username = 'tan');
