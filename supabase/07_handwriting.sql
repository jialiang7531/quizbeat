-- Handwriting questions: the pupil writes the answer, QuizBeat reads it and checks it.
-- A handwriting question has text starting with ✍ and its accepted answers in "choices"
-- (first one is the model answer; "~words" means "contains all these words"). correct = 0.
alter table public.answers add column if not exists written text;

create or replace function public.qb_norm(t text) returns text
language sql immutable set search_path = public as $$
  select trim(regexp_replace(regexp_replace(lower(coalesce(t, '')), '[^a-z0-9 ]+', ' ', 'g'), '\s+', ' ', 'g'))
$$;

create or replace function public.qb_write_match(p_texts text[], p_accept jsonb) returns text
language plpgsql immutable set search_path = public as $$
declare c text; a text; n text; ws text[]; nw text[];
begin
  foreach c in array coalesce(p_texts, '{}'::text[]) loop
    n := public.qb_norm(c);
    continue when n = '';
    nw := string_to_array(n, ' ');
    for a in select jsonb_array_elements_text(p_accept) loop
      if left(a, 1) = '~' then
        ws := string_to_array(public.qb_norm(substr(a, 2)), ' ');
        if cardinality(ws) > 0 and ws <@ nw then return c; end if;
      elsif n = public.qb_norm(a) then
        return c;
      end if;
    end loop;
  end loop;
  return null;
end $$;

create or replace function public.qb_answer_write(p_token uuid, p_attempt uuid, p_question uuid, p_texts text[], p_time_ms int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token); a public.attempts; x public.questions;
  ok boolean; pts int := 0; t int; st int; bonus int := 0; show boolean; mins int; hit text; wr text;
begin
  select * into a from public.attempts where id = p_attempt and student_id = u.id for update;
  if a.id is null or a.finished_at is not null then raise exception 'This attempt is closed'; end if;
  select quiz_minutes into mins from public.quizzes where id = a.quiz_id;
  if mins > 0 and now() > a.started_at + make_interval(mins => mins, secs => 30) then
    raise exception 'Time is up for this quiz';
  end if;
  select * into x from public.questions where id = p_question and quiz_id = a.quiz_id;
  if x.id is null then raise exception 'Unknown question'; end if;
  if exists (select 1 from public.answers where attempt_id = a.id and question_id = x.id) then
    raise exception 'Already answered';
  end if;
  t := greatest(0, least(coalesce(p_time_ms, x.time_limit * 1000), x.time_limit * 1000));
  hit := public.qb_write_match(p_texts[1:3], x.choices);
  ok := hit is not null;
  wr := left(coalesce(hit, nullif(trim(p_texts[1]), '')), 200);
  if ok then
    st := a.streak + 1;
    pts := round(x.points * (0.5 + 0.5 * (1 - t::numeric / (x.time_limit * 1000))));
    if x.points > 0 then bonus := least(st - 1, 5) * 100; end if;
    pts := pts + bonus;
  else
    st := 0;
  end if;
  insert into public.answers (attempt_id, question_id, choice, is_correct, time_ms, points, written)
  values (a.id, x.id, case when ok then 0 end, ok, t, pts, wr);
  update public.attempts set score = score + pts, correct_count = correct_count + ok::int, streak = st
   where id = a.id returning * into a;
  select show_answers into show from public.quizzes where id = a.quiz_id;
  return jsonb_build_object('correct', ok, 'correct_choice', case when show or ok then 0 end,
    'written', wr, 'points', pts, 'bonus', bonus, 'streak', st, 'score', a.score);
end $$;

-- Every answer in a quiz, for the teacher's per-pupil sheets and question dashboard.
create or replace function public.qb_quiz_answers(p_token uuid, p_quiz uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']);
begin
  if not public.qb_can_manage_quiz(u, p_quiz) then raise exception 'Not your quiz'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'attempt_id', n.attempt_id, 'question_id', n.question_id,
      'choice', n.choice, 'written', n.written, 'is_correct', n.is_correct, 'points', n.points, 'time_ms', n.time_ms))
    from public.answers n join public.attempts a on a.id = n.attempt_id where a.quiz_id = p_quiz), '[]'::jsonb);
end $$;

-- Teacher overrides a mark (e.g. the handwriting was right but read wrongly).
create or replace function public.qb_mark_answer(p_token uuid, p_answer uuid, p_correct boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.app_users := public.qb_user(p_token, array['admin','teacher']); n public.answers; a public.attempts; x public.questions; np int;
begin
  select * into n from public.answers where id = p_answer for update;
  if n.id is null then raise exception 'Answer not found'; end if;
  select * into a from public.attempts where id = n.attempt_id for update;
  if not public.qb_can_manage_quiz(u, a.quiz_id) then raise exception 'Not your quiz'; end if;
  if n.is_correct = p_correct then return jsonb_build_object('ok', true); end if;
  select * into x from public.questions where id = n.question_id;
  np := case when p_correct then x.points else 0 end;
  update public.answers set is_correct = p_correct, points = np where id = n.id;
  update public.attempts set correct_count = correct_count + case when p_correct then 1 else -1 end,
    score = greatest(0, score - n.points + np) where id = a.id;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.qb_answer_write(uuid, uuid, uuid, text[], int) from public;
revoke all on function public.qb_quiz_answers(uuid, uuid) from public;
revoke all on function public.qb_mark_answer(uuid, uuid, boolean) from public;
grant execute on function public.qb_answer_write(uuid, uuid, uuid, text[], int) to anon;
grant execute on function public.qb_quiz_answers(uuid, uuid) to anon;
grant execute on function public.qb_mark_answer(uuid, uuid, boolean) to anon;
