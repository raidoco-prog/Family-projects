import { createHash } from "node:crypto";
import { NextResponse, type NextRequest } from "next/server";
import { createAdminClient } from "@/lib/supabase/admin";
import {
  configureWebPush,
  materialiseRecurring,
  queueDigest,
  queueEventNotifications,
  queueTaskNotifications,
  readKeyEnv,
  sendPending,
  syncHolidays,
  type CronReport,
} from "@/lib/notifications";
import { syncCalendars, type CalendarReport } from "@/lib/gcal";

export const dynamic = "force-dynamic";

/**
 * Whether the caller holds the secret cron.sql generated.
 *
 * Checked against the database rather than an environment variable, so there
 * is one copy. Two hand-pasted copies had to match exactly, and a mismatch
 * was a 401 with nothing to show which side was wrong.
 */
async function isCron(db: ReturnType<typeof createAdminClient>, token: string) {
  // Installs that already pasted a secret into Vercel keep working until
  // cron.sql is next run.
  if (token === readKeyEnv("CRON_SECRET")) return true;

  const { data, error } = await db
    .from("cron_auth")
    .select("secret_hash")
    .maybeSingle<{ secret_hash: string }>();
  if (error) throw new Error(`cron_auth: ${error.message}`);
  // Comparing digests, so timing says nothing useful about the secret.
  return data?.secret_hash === createHash("sha256").update(token).digest("hex");
}

/**
 * Records that the schedule reached the app, and how the run went.
 *
 * Written on failure too: a run that crashed used to leave no trace, so the
 * settings screen said the job had never run and sent people to fix a
 * schedule that was working.
 */
async function heartbeat(
  db: ReturnType<typeof createAdminClient>,
  now: Date,
  report: CronReport,
  note: string | null,
) {
  const { error } = await db.from("cron_runs").upsert(
    {
      id: true,
      ran_at: now.toISOString(),
      queued: report.queued,
      sent: report.sent,
      failed: report.failed,
      note,
    },
    { onConflict: "id" },
  );
  // Bookkeeping only. The reminders already went out by this point.
  if (error) console.warn("cron heartbeat:", error.message);
}

/**
 * Driven by pg_cron every 15 minutes.
 *
 * Vercel's free tier caps cron at once a day, which is useless for a "one
 * hour before" reminder, so the schedule lives in Postgres and calls this
 * route through pg_net. The secret cron.sql generates is what stops anyone else from
 * doing the same.
 */
export async function POST(request: NextRequest) {
  const token = request.headers.get("authorization")?.match(/^Bearer (\S+)$/)?.[1];
  if (!token) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  let db: ReturnType<typeof createAdminClient>;
  try {
    db = createAdminClient();
    if (!(await isCron(db, token))) {
      return NextResponse.json({ error: "unauthorized" }, { status: 401 });
    }
  } catch (err) {
    const error = err instanceof Error ? err.message : "authorization failed";
    return NextResponse.json({ error }, { status: 500 });
  }

  // Deliberately not a guard any more. Push needs VAPID keys; the calendar
  // sync does not, and refusing the whole request meant a household that had
  // not set up notifications yet got no calendar either — with a 500 that
  // named VAPID and said nothing about the calendar.
  const pushReady = configureWebPush();

  const now = new Date();

  const report: CronReport = {
    holidaysSynced: 0,
    occurrencesMaterialised: 0,
    queued: 0,
    sent: 0,
    skippedQuiet: 0,
    skippedPreference: 0,
    noSubscription: 0,
    failed: 0,
    expired: 0,
    prunedSubscriptions: 0,
  };

  // One household for now; the timezone is read rather than assumed.
  const { data: household } = await db
    .from("households")
    .select("timezone")
    .limit(1)
    .maybeSingle<{ timezone: string }>();
  const timeZone = household?.timezone || "Asia/Jerusalem";

  // Runs before the reminder pass so an event that arrived from Google in
  // this same tick already has its reminders built, instead of waiting a
  // further fifteen minutes. A calendar failure must not stop the
  // reminders, which is why it has its own try.
  let calendar: CalendarReport | { error: string };
  try {
    calendar = await syncCalendars(db, now, timeZone);
  } catch (err) {
    calendar = { error: err instanceof Error ? err.message : "calendar sync failed" };
  }

  try {
    // Before anything reads events: a holiday that is not a row yet cannot
    // get a reminder built for it.
    report.holidaysSynced = await syncHolidays(db, now, timeZone);
    report.occurrencesMaterialised = await materialiseRecurring(db, now, timeZone);
    report.queued =
      (await queueEventNotifications(db, now)) +
      (await queueTaskNotifications(db, now, timeZone)) +
      (await queueDigest(db, now, timeZone));

    // Queueing still happens without VAPID: the rows wait in the outbox and
    // go out on the first run after the keys are set.
    if (pushReady) await sendPending(db, now, timeZone, report);
  } catch (err) {
    const error = err instanceof Error ? err.message : "cron failed";
    await heartbeat(db, now, report, error);
    return NextResponse.json({ error, report, calendar }, { status: 500 });
  }

  await heartbeat(db, now, report, pushReady ? null : "VAPID keys are not set");

  return NextResponse.json({
    ok: true,
    at: now.toISOString(),
    ...report,
    calendar,
    ...(pushReady ? {} : { push: "VAPID keys are not set — nothing was sent" }),
  });
}
