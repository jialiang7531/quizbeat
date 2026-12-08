-- Speaking questions (phase 2): the pupil says a word or sentence and Azure Speech scores the pronunciation.
-- A speaking question has text starting with 🎤 (optional picture "img:buku|" after it, then the instruction).
-- choices[0] = what the pupil must say, choices[1] = 'pass:NN' (pass mark 0-100),
-- optional 'audio:<file>' = the teacher's own recording in the public "speak" storage bucket. correct = 0.
--
-- Marking happens in the Edge Function "pronounce" (it holds the Azure key). The two functions below are
-- callable only with the service role key, so a pupil cannot send a made-up score from the browser.

alter table public.answers add column if not exists speak_score int;

insert into storage.buckets (id, name, public)
values ('speak', 'speak', true)
on conflict (id) do nothing;

-- Pass mark from a question's choices (default 60).
create or replace function public.qb_speak_pass(p_choices jsonb) returns int
language sql immutable set search_path = public as $$
  select coalesce((select least(100, greatest(0, substring(c from '^pass:(\d{1,3})$')::int))
                     from jsonb_array_elements_text(p_choices) c where c ~ '^pass:\d{1,3}$' limit 1), 60)
$$;

-- Step 1 (Edge Function): check the attempt and get what the pupil must say.
create or replace function public.qb_speak_target(p_token uuid, p_attempt uuid, p_question uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token); a public.attempts; x public.questions;
begin
  select * into a from public.attempts where id = p_attempt and student_id = u.id;
  if a.id is null or a.finished_at is not null then raise exception 'This attempt is closed'; end if;
  select * into x from public.questions where id = p_question and quiz_id = a.quiz_id;
  if x.id is null or left(x.text, 1) <> '🎤' then raise exception 'Not a speaking question'; end if;
  if exists (select 1 from public.answers where attempt_id = a.id and question_id = x.id) then
    raise exception 'Already answered';
  end if;
  return jsonb_build_object('text', x.choices->>0, 'pass', public.qb_speak_pass(x.choices));
end $$;

-- Step 2 (Edge Function): record the scored answer. Same points rules as the other question types.
create or replace function public.qb_answer_speak(p_token uuid, p_attempt uuid, p_question uuid,
  p_heard text, p_score int, p_time_ms int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token); a public.attempts; x public.questions;
  ok boolean; pts int := 0; t int; st int; bonus int := 0; show boolean; mins int; pass int; sc int;
begin
  select * into a from public.attempts where id = p_attempt and student_id = u.id for update;
  if a.id is null or a.finished_at is not null then raise exception 'This attempt is closed'; end if;
  select quiz_minutes into mins from public.quizzes where id = a.quiz_id;
  if mins > 0 and now() > a.started_at + make_interval(mins => mins, secs => 60) then
    raise exception 'Time is up for this quiz';
  end if;
  select * into x from public.questions where id = p_question and quiz_id = a.quiz_id;
  if x.id is null or left(x.text, 1) <> '🎤' then raise exception 'Not a speaking question'; end if;
  if exists (select 1 from public.answers where attempt_id = a.id and question_id = x.id) then
    raise exception 'Already answered';
  end if;
  t := greatest(0, least(coalesce(p_time_ms, x.time_limit * 1000), x.time_limit * 1000));
  pass := public.qb_speak_pass(x.choices);
  sc := case when p_score is null then null else greatest(0, least(100, p_score)) end;
  ok := sc is not null and sc >= pass;
  if ok then
    st := a.streak + 1;
    pts := round(x.points * (0.5 + 0.5 * (1 - t::numeric / (x.time_limit * 1000))));
    if x.points > 0 then bonus := least(st - 1, 5) * 100; end if;
    pts := pts + bonus;
  else
    st := 0;
  end if;
  insert into public.answers (attempt_id, question_id, choice, is_correct, time_ms, points, written, speak_score)
  values (a.id, x.id, case when ok then 0 end, ok, t, pts, left(nullif(trim(p_heard), ''), 200), sc);
  update public.attempts set score = score + pts, correct_count = correct_count + ok::int, streak = st
   where id = a.id returning * into a;
  select show_answers into show from public.quizzes where id = a.quiz_id;
  return jsonb_build_object('correct', ok, 'correct_choice', case when show or ok then 0 end,
    'written', left(nullif(trim(p_heard), ''), 200), 'speak_score', sc, 'pass', pass,
    'points', pts, 'bonus', bonus, 'streak', st, 'score', a.score);
end $$;

-- Teacher's answer list now includes the speaking score.
create or replace function public.qb_quiz_answers(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'attempt_id', n.attempt_id, 'question_id', n.question_id,
      'choice', n.choice, 'written', n.written, 'speak_score', n.speak_score, 'is_correct', n.is_correct,
      'points', n.points, 'time_ms', n.time_ms))
    from public.answers n join public.attempts a on a.id = n.attempt_id where a.quiz_id = p_quiz), '[]'::jsonb);
end $$;

revoke all on function public.qb_speak_pass(jsonb) from public, anon, authenticated;
revoke all on function public.qb_speak_target(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.qb_answer_speak(uuid, uuid, uuid, text, int, int) from public, anon, authenticated;
grant execute on function public.qb_speak_pass(jsonb) to service_role;
grant execute on function public.qb_speak_target(uuid, uuid, uuid) to service_role;
grant execute on function public.qb_answer_speak(uuid, uuid, uuid, text, int, int) to service_role;
