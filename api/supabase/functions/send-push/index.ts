// send-push: takes queued push notifications from the database and sends them through Expo's push service.
//
// How it runs: something calls this function on a schedule (for example every minute, with the service role
// key as the bearer token). It claims a batch with push_claim(), posts it to Expo, and reports each result with
// push_report(): sent, retry later (up to 5 attempts), or a phone that no longer exists (its token is disabled).
//
// Not configured by the migrations: the schedule and the Expo credentials (FCM for Android, APNs for iOS live in
// the Expo project). Until those exist and a real phone has registered a token, nothing here has been run
// against Expo. Deploy: `supabase functions deploy send-push`. Environment: SUPABASE_URL and
// SUPABASE_SERVICE_ROLE_KEY are provided by Supabase; EXPO_ACCESS_TOKEN is optional (needed only when the Expo
// project has enhanced push security turned on).

import { createClient } from 'npm:@supabase/supabase-js@2';
import { messageFor } from './messages.ts';

const EXPO_URL = 'https://exp.host/--/api/v2/push/send';
const BATCH = 50;

type Claimed = { id: number; token: string; kind: string; params: Record<string, unknown>; notification_id: string };
type Ticket = { status: 'ok' | 'error'; message?: string; details?: { error?: string } };

Deno.serve(async (req) => {
  const url = Deno.env.get('SUPABASE_URL');
  const key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !key) {
    return new Response('not configured', { status: 500 });
  }
  // Valid JWTs include the public anon key, so check for the service role key itself.
  if (req.headers.get('Authorization') !== `Bearer ${key}`) {
    return new Response('forbidden', { status: 403 });
  }

  const db = createClient(url, key, { auth: { persistSession: false } });
  const { data, error } = await db.rpc('push_claim', { p_limit: BATCH });
  if (error) {
    return new Response(`claim failed: ${error.message}`, { status: 500 });
  }
  const jobs = (data ?? []) as Claimed[];
  if (jobs.length === 0) {
    return Response.json({ claimed: 0, sent: 0 });
  }

  const headers: Record<string, string> = { 'Content-Type': 'application/json', Accept: 'application/json' };
  const expoToken = Deno.env.get('EXPO_ACCESS_TOKEN');
  if (expoToken) {
    headers.Authorization = `Bearer ${expoToken}`;
  }
  const messages = jobs.map((j) => {
    const m = messageFor(j.kind, j.params);
    return { to: j.token, title: m.title, body: m.body, sound: 'default', data: { kind: j.kind, ...j.params } };
  });

  let results: { id: number; ok: boolean; error?: string; dead_token?: string }[];
  try {
    const res = await fetch(EXPO_URL, { method: 'POST', headers, body: JSON.stringify(messages) });
    if (!res.ok) {
      throw new Error(`Expo answered ${res.status}`);
    }
    const tickets = ((await res.json()) as { data: Ticket[] }).data;
    results = jobs.map((j, i) => {
      const t = tickets[i];
      if (t?.status === 'ok') {
        return { id: j.id, ok: true };
      }
      const dead = t?.details?.error === 'DeviceNotRegistered';
      return { id: j.id, ok: false, error: t?.details?.error ?? t?.message ?? 'no ticket', dead_token: dead ? j.token : undefined };
    });
  } catch (e) {
    // The whole call failed: everything goes back to the queue (until its 5 attempts are used).
    results = jobs.map((j) => ({ id: j.id, ok: false, error: String(e instanceof Error ? e.message : e) }));
  }

  const { error: reportError } = await db.rpc('push_report', { p_results: results });
  if (reportError) {
    return new Response(`report failed: ${reportError.message}`, { status: 500 });
  }
  return Response.json({ claimed: jobs.length, sent: results.filter((r) => r.ok).length });
});
