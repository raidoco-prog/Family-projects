-- ⬇️⬇️⬇️  שתי השורות הבאות הן היחידות שצריך לשנות.  ⬇️⬇️⬇️
--        מחליפים רק את מה שבין הגרשיים, ומריצים הכל.

select set_config('fp.app_url', 'https://your-app.vercel.app',          false),
       set_config('fp.secret',  'paste-the-same-value-as-CRON_SECRET',  false);

-- ⬆️⬆️⬆️  מכאן ומטה אין מה לגעת.  ⬆️⬆️⬆️
-- ============================================================
--  תזמון ההתראות
--
--  להרצה ב-SQL Editor של Supabase *אחרי* ש-web/ עלה לאוויר.
--
--  למה כאן ולא ב-Vercel: התוכנית החינמית של Vercel מגבילה קרון
--  להרצה אחת ביום, וזה חסר תועלת לתזכורת "שעה לפני".
--  pg_cron רץ כל רבע שעה בחינם.
--
--  הקובץ עוצר מיד אם השורות לא הוחלפו, ובסוף שולח קריאת בדיקה
--  אחת ומדפיס מה האפליקציה ענתה. שתי התוספות האלה נכתבו אחרי
--  שהקובץ הורץ כמות שהוא: המשימה נרשמה בהצלחה, פנתה לכתובת
--  הדוגמה, ושאילתת האישור בסוף דיווחה «נרשמה» — כי זו האמת. היא
--  פשוט לא השאלה. שבוע עבר בלי תזכורות ובלי שום דבר שאפשר
--  להצביע עליו.
--
--  שתי הערכים יושבים בראש הקובץ, ולא בתוך הבלוק שמשתמש בהם,
--  מסיבה אחת: לחפש שורה מסוימת באמצע מאה שורות של SQL זה בדיוק
--  המקום שבו אדם מחליף את הדבר הלא נכון, או מוחק גרש.
-- ============================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;

do $$
declare
  app_url     text := btrim(current_setting('fp.app_url', true), E' \t\r\n');
  cron_secret text := btrim(current_setting('fp.secret',  true), E' \t\r\n');
begin
  -- ------------------------------------------------------------
  --  לעצור לפני שנרשמת משימה שתפנה לשומקום, כל רבע שעה, לנצח.
  -- ------------------------------------------------------------
  if app_url like '%your-app.vercel.app%' then
    raise exception E'\n\n  לא הוחלפה הכתובת.\n'
      '  שנו את app_url לכתובת האמיתית של האפליקציה ב-Vercel,\n'
      '  למשל https://family-projects.vercel.app — ואז הריצו שוב.\n';
  end if;

  if cron_secret like 'paste-the-same-value%' or length(cron_secret) < 16 then
    raise exception E'\n\n  לא הוחלף הסוד.\n'
      '  שנו את cron_secret לאותו ערך שנמצא ב-CRON_SECRET במשתני\n'
      '  הסביבה של Vercel — ואז הריצו שוב.\n';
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

  -- ------------------------------------------------------------
  --  קריאת בדיקה אחת, עכשיו, במקום להמתין לרבע השעה הבא.
  --  המזהה נשמר כדי שהתשובה שתוצג תהיה של הקריאה הזו ולא של אחרת.
  -- ------------------------------------------------------------
  perform set_config('fp.request_id', net.http_post(
    url     := app_url || '/api/cron/notify',
    headers := jsonb_build_object(
                 'Content-Type',  'application/json',
                 'Authorization', 'Bearer ' || cron_secret),
    body    := '{}'::jsonb,
    timeout_milliseconds := 55000
  )::text, false);
end
$$;

-- pg_net שולח רק אחרי commit, והעורך מריץ את כל הקובץ כטרנזקציה אחת.
-- בלי השורה הזו הקריאה יוצאת רק בסוף, והבדיקה שלמטה תמיד ריקה.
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
      then 'ה-CRON_SECRET כאן שונה מזה שב-Vercel, או שלא נעשה Redeploy אחרי השינוי'
    when r.status_code = 401 then 'Vercel חסם את הכתובת. קחו את הדומיין הקבוע מ-Settings ‹ Domains'
    when r.status_code = 404 then 'הכתובת שגויה, או שהפריסה ישנה'
    when r.status_code = 500 then 'האפליקציה נכשלה — הסיבה בעמודה «מה חזר»'
    when r.status_code is null then 'האפליקציה לא ענתה — הסיבה בעמודה «מה חזר»'
    else 'תשובה לא צפויה — ראו «מה חזר»'
  end                                               as "מסקנה"
from (select 1) one
left join net._http_response r
  on r.id = current_setting('fp.request_id')::bigint;
