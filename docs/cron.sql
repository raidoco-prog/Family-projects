-- ⬇️  בהתקנה ראשונה מחליפים רק את הכתובת שבין הגרשיים.
--     בהרצה חוזרת אין צורך לשנות כלום: הכתובת שכבר רשומה נשמרת.

select set_config('fp.app_url', 'https://your-app.vercel.app', false);

-- ⬆️  מכאן ומטה אין מה לגעת.
-- ============================================================
--  תזמון ההתראות
--
--  להרצה ב-SQL Editor של Supabase *אחרי* ש-web/ עלה לאוויר.
--  בטוח להריץ שוב.
--
--  למה כאן ולא ב-Vercel: התוכנית החינמית של Vercel מגבילה קרון
--  להרצה אחת ביום, וזה חסר תועלת לתזכורת "שעה לפני".
--  pg_cron רץ כל רבע שעה בחינם.
--
--  הסוד שמזהה את הקרון בפני האפליקציה נוצר כאן ונבדק מול המסד.
--  קודם הוא הועתק ידנית גם ל-Vercel, וכל הבדל בין שני העותקים היה
--  401 שאי אפשר לראות את סיבתו.
-- ============================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- רק טביעת אצבע של הסוד. בלי אף מדיניות RLS, ולכן רק השרת קורא אותה.
create table if not exists cron_auth (
  id           boolean primary key default true check (id),
  secret_hash  text not null
);
alter table cron_auth enable row level security;
revoke all on cron_auth from anon, authenticated;
grant select on cron_auth to service_role;
notify pgrst, 'reload schema';

do $$
declare
  app_url     text := btrim(current_setting('fp.app_url', true), E' \t\r\n');
  -- 244 סיביות אקראיות.
  cron_secret text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  if app_url like '%your-app.vercel.app%' then
    select substring(command from $r$'(https?://[^']+)/api/cron/notify'$r$)
      into app_url
      from cron.job where jobname = 'family-notify';
  end if;

  -- לעצור לפני שנרשמת משימה שתפנה לשומקום, כל רבע שעה, לנצח.
  if app_url is null or app_url like '%your-app.vercel.app%' then
    raise exception E'\n\n  לא הוחלפה הכתובת.\n'
      '  בשורה הראשונה, החליפו את https://your-app.vercel.app\n'
      '  בכתובת הקבועה מ-Vercel ‹ Settings ‹ Domains — ואז הריצו שוב.\n';
  end if;

  if app_url not like 'https://%' then
    raise exception E'\n\n  הכתובת חייבת להתחיל ב-https:// .\n';
  end if;

  -- כתובת של פריסה בודדת, ולא הדומיין היציב.
  --
  -- ב-Vercel לכל בנייה יש כתובת משלה עם קוד אקראי באמצע, והיא
  -- מוקפאת על אותה בנייה לנצח. קרון שמצביע עליה יעבוד מצוין היום,
  -- ובפריסה הבאה ימשיך לדבר עם גרסה ישנה — בלי שגיאה, בלי סימן,
  -- ובלי שום דבר שיקשר בין «עדכנתי את האפליקציה» ל«התזכורות
  -- מוזרות». זו בדיוק צורת הכשל שכבר עלתה כאן שבועות.
  if app_url ~ '-[a-z0-9]{9}-[a-z0-9-]+\.vercel\.app' then
    raise exception E'\n\n  זו כתובת של פריסה בודדת, לא הדומיין הקבוע.\n'
      '  היא מוקפאת על בנייה אחת, והקרון היה נתקע עליה אחרי הפריסה הבאה.\n'
      '  קחו את הכתובת הקצרה מ-Vercel ‹ Settings ‹ Domains —\n'
      '  זו שאין בה קוד אקראי באמצע.\n';
  end if;

  -- שגיאה נפוצה: מדביקים את הכתובת עם / בסוף, ואז הקריאה יוצאת
  -- אל //api/cron/notify ומקבלת 404.
  app_url := rtrim(app_url, '/');

  perform cron.unschedule('family-notify')
    where exists (select 1 from cron.job where jobname = 'family-notify');

  insert into cron_auth (id, secret_hash)
  values (true, encode(sha256(convert_to(cron_secret, 'UTF8')), 'hex'))
  on conflict (id) do update set secret_hash = excluded.secret_hash;

  -- 55 שניות ולא 5, ברירת המחדל של pg_net: הרצה שכוללת סנכרון יומן
  -- יכולה לקחת יותר, ואז היא נרשמת ככישלון אף שהצליחה.
  perform cron.schedule(
    'family-notify',
    '*/15 * * * *',
    format(
      $q$select net.http_post(
           url     := %L,
           headers := jsonb_build_object(
                        'Content-Type',  'application/json',
                        'Authorization', %L),
           body    := '{}'::jsonb,
           timeout_milliseconds := 55000
         )$q$,
      app_url || '/api/cron/notify',
      'Bearer ' || cron_secret
    )
  );
end
$$;

-- העורך מריץ את כל הקובץ כטרנזקציה אחת. ה-commit הראשון חושף לאפליקציה
-- את הסוד החדש, וההמתנה נותנת ל-API של Supabase להכיר את הטבלה.
commit;
select pg_sleep(3);

-- קריאת בדיקה אחת, זהה לזו שהמשימה תשלח. המזהה נשמר כדי שהתשובה
-- שתוצג תהיה שלה ולא של קריאה אחרת.
do $$
declare
  v_command text;
  v_id      bigint;
begin
  select command into v_command from cron.job where jobname = 'family-notify';
  execute v_command into v_id;
  perform set_config('fp.request_id', v_id::text, false);
end
$$;

-- pg_net שולח רק אחרי commit.
commit;

-- ממתינים לתשובה, עד 30 שניות.
do $$
begin
  for i in 1..60 loop
    exit when exists (select 1 from net._http_response
                       where id = current_setting('fp.request_id')::bigint);
    perform pg_sleep(0.5);
  end loop;
end
$$;

-- ------------------------------------------------------------
--  מה האפליקציה ענתה
--
--  זו חייבת להיות השאילתה האחרונה בקובץ: העורך של Supabase מציג
--  רק את התוצאה של הפקודה האחרונה.
-- ------------------------------------------------------------
select
  coalesce(r.status_code::text, 'אין תשובה')        as "קוד",
  left(coalesce(r.content, r.error_msg, ''), 300)   as "מה חזר",
  case
    when r.id is null then 'עוד אין תשובה. חכו דקה והריצו את check-notifications.sql'
    when r.status_code = 200 then 'תקין — תזכורות יישלחו מעכשיו, בדיקה כל רבע שעה'
    when r.status_code = 401 and r.content like '%"unauthorized"%'
      then 'האפליקציה מחוברת למסד אחר, או שהפריסה ישנה'
    when r.status_code = 401 then 'Vercel חסם את הכתובת. קחו את הדומיין הקבוע מ-Settings ‹ Domains'
    when r.status_code = 404 then 'הכתובת שגויה, או שהפריסה ישנה'
    when r.status_code = 500 then 'האפליקציה נכשלה — הסיבה בעמודה «מה חזר»'
    when r.status_code is null then 'האפליקציה לא ענתה — הסיבה בעמודה «מה חזר»'
    else 'תשובה לא צפויה — ראו «מה חזר»'
  end                                               as "מסקנה"
from (select 1) one
left join net._http_response r
  on r.id = current_setting('fp.request_id')::bigint;
