begin;

create or replace function public.diary_save_observed_plan(
  expected_version integer, document_content jsonb, execution_id bigint default null
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := yeobaek_private.require_session();
  observed_at timestamptz;
  observed_day date;
  study jsonb;
  days jsonb;
  count_days integer;
  last_day jsonb;
  same_day boolean;
  sources jsonb;
  total_minutes numeric;
  has_saved_run boolean;
  entry jsonb;
  min_start timestamptz;
begin
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(actor::text, 732));
  observed_at := clock_timestamp();
  observed_day := (observed_at at time zone 'Asia/Seoul')::date;
  perform public.diary_documents('put', 'plans', actor, expected_version, document_content);

  select content into study from yeobaek_private.documents where owner_id = actor and kind = 'study';
  days := coalesce(study->'days', '[]'::jsonb);
  count_days := jsonb_array_length(days);
  last_day := days->(count_days - 1);
  same_day := coalesce((last_day->>'date')::date = observed_day, false);

  if study is not null then
    if study->>'scope' is distinct from 'account_executions'
       or (not same_day and count_days >= 5)
       or (same_day and count_days = 2 and study ? 'change') then return study; end if;
    if count_days >= 2 and (not same_day or count_days > 2) then
      if not study ? 'change' then return study; end if;
      min_start := date_trunc('minute', (study->'change'->>'changed_at')::timestamptz);
    end if;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
      'id', run->'id', 'task_id', task->'id', 'plan_id', plan->'id',
      'title', task->'title', 'minutes', run->'actual_minutes'
    ) order by run->>'started_at', run->>'id'), '[]'::jsonb),
    sum((run->>'actual_minutes')::numeric),
    coalesce(bool_or(run->>'id' = execution_id::text), false)
  into sources, total_minutes, has_saved_run
  from jsonb_array_elements(document_content->'plans') plan
  join jsonb_array_elements(document_content->'tasks') task on task->'plan_id' = plan->'id'
  join jsonb_array_elements(document_content->'executions') run on run->'task_id' = task->'id'
  where plan->>'deleted_at' is null and task->>'deleted_at' is null
    and run->>'deleted_at' is null
    and ((run->>'started_at')::timestamptz at time zone 'Asia/Seoul')::date = observed_day
    and (run->>'ended_at')::timestamptz <= observed_at
    and (min_start is null or (run->>'started_at')::timestamptz >= min_start);

  if not same_day and (not has_saved_run or (last_day->>'date')::date > observed_day) then return study; end if;
  if study is null then
    study := jsonb_build_object(
      'question', '과제를 시작하기 전에 첫 할 일을 한 줄로 적으면 하루 실제 작업 시간이 늘어날까?',
      'metric', '실제 과제 작업 시간', 'unit', '분',
      'calculation', '서울 시간 기준 당일에 시작한 유효 실행 기록의 작업 시간 합계',
      'rule', '평소 방식대로 과제를 시작하고, 시작 전에 첫 할 일을 한 줄로 정하는 절차를 추가하지 않는다.',
      'configured_at', observed_at, 'scope', 'account_executions'
    );
  end if;
  -- Leave an explicitly recorded zero intact if no executions exist for that date.
  if same_day and total_minutes is null and last_day->'value' = '0'::jsonb
     and last_day->'sources' = '[]'::jsonb then return study; end if;
  entry := jsonb_build_object('date', observed_day, 'value', total_minutes, 'sources', sources);
  if same_day then
    if last_day->'value' = entry->'value' and last_day->'sources' = sources then return study; end if;
    days := jsonb_set(days, array[(count_days - 1)::text], last_day || entry);
  else
    days := days || jsonb_build_array(entry || jsonb_build_object('recorded_at', observed_at));
  end if;
  study := jsonb_set(study, '{days}', days);
  insert into yeobaek_private.documents(owner_id, kind, content) values (actor, 'study', study)
  on conflict (owner_id, kind) do update
  set content = excluded.content, version = yeobaek_private.documents.version + 1;
  return study;
end
$$;
revoke all on function public.diary_save_observed_plan(integer,jsonb,bigint) from public, anon, authenticated;
grant execute on function public.diary_save_observed_plan(integer,jsonb,bigint) to authenticated;

-- Switch earlier automatically configured studies without rewriting recorded days.
update yeobaek_private.documents
set content = content || jsonb_build_object(
    'scope', 'account_executions',
    'calculation', '서울 시간 기준 당일에 시작한 유효 실행 기록의 작업 시간 합계'
  ),
  version = version + 1
where kind = 'study'
  and content ? 'plan_id'
  and content->>'calculation' = '선택한 계획에서 서울 기준 당일에 시작한 실제 작업 시간의 합계';

create or replace function public.diary_study(operation text, details jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := yeobaek_private.require_session();
  moment timestamptz;
  today date;
  current_state jsonb;
  days jsonb;
  count_days integer;
  metric_value numeric;
  entry jsonb;
  plans_state jsonb;
  study_plan jsonb;
  sources jsonb;
begin
  if jsonb_typeof(details) is distinct from 'object' or octet_length(details::text) > 16384 then
    raise sqlstate 'PT400' using message = 'Invalid study input';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(actor::text, 732));
  moment := clock_timestamp();
  today := (moment at time zone 'Asia/Seoul')::date;
  select content into current_state from yeobaek_private.documents where owner_id = actor and kind = 'study';

  if operation = 'start' then
    if current_state is not null then
      raise sqlstate 'PT409' using message = 'The study has already started';
    end if;
    if nullif(btrim(details->>'question'), '') is null or nullif(btrim(details->>'rule'), '') is null then
      raise sqlstate 'PT400' using message = 'Complete the question, metric, unit, calculation and rule';
    end if;
    if details->>'mode' = 'execution' then
      select p into study_plan
      from yeobaek_private.documents d
      cross join lateral jsonb_array_elements(d.content->'plans') p
      where d.owner_id = actor and d.kind = 'plans' and p->>'id' = details->>'plan_id' and p->>'deleted_at' is null;
      if study_plan is null then
        raise sqlstate 'PT400' using message = 'Select one of your active plans';
      end if;
      details := details || jsonb_build_object('metric', '실제 실행 시간', 'unit', '분',
        'calculation', '선택한 계획에서 서울 기준 당일에 시작한 유효 실행 기록의 실제 시간 합계');
    elsif nullif(btrim(details->>'metric'), '') is null or nullif(btrim(details->>'unit'), '') is null or
          nullif(btrim(details->>'calculation'), '') is null then
      raise sqlstate 'PT400' using message = 'Complete the metric, unit and calculation';
    end if;
    current_state := jsonb_build_object(
      'question', btrim(details->>'question'), 'metric', btrim(details->>'metric'),
      'unit', btrim(details->>'unit'), 'calculation', btrim(details->>'calculation'),
      'rule', btrim(details->>'rule'), 'configured_at', moment, 'days', '[]'::jsonb
    );
    if study_plan is not null then
      current_state := current_state || jsonb_build_object('plan_id', study_plan->'id', 'plan_title', study_plan->'title');
    end if;
    insert into yeobaek_private.documents(owner_id, kind, content) values (actor, 'study', current_state);
    return current_state;
  end if;

  if current_state is null then
    raise sqlstate 'PT409' using message = 'Set the study rules first';
  end if;
  days := current_state->'days';
  count_days := jsonb_array_length(days);

  if operation = 'change' then
    if count_days <> 2 or current_state ? 'change' then
      raise sqlstate 'PT409' using message = 'Change one rule after day 2 and before day 3';
    end if;
    if nullif(btrim(details->>'rule'), '') is null or nullif(btrim(details->>'reason'), '') is null
       or btrim(details->>'rule') = current_state->>'rule' then
      raise sqlstate 'PT400' using message = 'Enter a different rule and the reason';
    end if;
    entry := jsonb_build_object('rule', btrim(details->>'rule'), 'reason', btrim(details->>'reason'),
      'changed_at', moment, 'based_on', jsonb_build_array(days->0->>'date', days->1->>'date'));
    current_state := jsonb_set(current_state, '{change}', entry);
  elsif operation = 'record' then
    if current_state->>'scope' = 'account_executions' then
      raise sqlstate 'PT400' using message = 'Save an execution to update this study';
    end if;
    if count_days >= 5 or (count_days = 2 and not current_state ? 'change') then
      raise sqlstate 'PT409' using message = 'Check the five-day limit and the required rule change';
    end if;
    if count_days > 0 and today <= (days->(count_days-1)->>'date')::date then
      raise sqlstate 'PT409' using message = 'Use a different Seoul date for each entry';
    end if;
    if current_state ? 'plan_id' then
      select content into plans_state from yeobaek_private.documents where owner_id = actor and kind = 'plans';
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', run->'id', 'task_id', task->'id', 'title', task->'title',
        'minutes', run->'actual_minutes') order by run->>'started_at', run->>'id'), '[]'::jsonb),
        sum((run->>'actual_minutes')::numeric)
      into sources, metric_value
      from jsonb_array_elements(plans_state->'plans') plan
      cross join lateral jsonb_array_elements(plans_state->'tasks') task
      join lateral jsonb_array_elements(plans_state->'executions') run on run->'task_id' = task->'id'
      where plan->'id' = current_state->'plan_id' and plan->>'deleted_at' is null
        and task->'plan_id' = plan->'id' and task->>'deleted_at' is null and run->>'deleted_at' is null
        and ((run->>'started_at')::timestamptz at time zone 'Asia/Seoul')::date = today;
      if metric_value is null and details->>'zero' = 'on' then
        metric_value := 0;
      end if;
    else
      if not details ? 'value' or
         (details->>'value' is not null and (details->>'value') !~ '^[0-9]{1,9}(\.[0-9]{1,4})?$') then
        raise sqlstate 'PT400' using message = 'Enter a nonnegative value or explicitly mark it missing';
      end if;
      metric_value := (details->>'value')::numeric;
    end if;
    entry := jsonb_build_object('date', today, 'recorded_at', moment, 'value', metric_value);
    if sources is not null then
      entry := entry || jsonb_build_object('sources', sources);
    end if;
    current_state := jsonb_set(current_state, '{days}', days || jsonb_build_array(entry));
  else
    raise sqlstate 'PT400' using message = 'Invalid study operation';
  end if;

  update yeobaek_private.documents set content = current_state, version = version + 1
  where owner_id = actor and kind = 'study';
  return current_state;
end
$$;
revoke all on function public.diary_study(text,jsonb) from public, anon, authenticated;
grant execute on function public.diary_study(text,jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
commit;
