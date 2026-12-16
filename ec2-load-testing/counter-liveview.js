// k6 load test for the Counter LiveView dashboard.
//
// Every virtual user (VU) behaves like one browser tab: it loads the page,
// opens the LiveView websocket, joins, sends heartbeats, clicks +/- now and
// then, and receives the live updates every other user's clicks cause.
//
// Usage (see README.md for the full walkthrough):
//
//   k6 run -e TARGETS='10.0.1.10|3.106.145.118' -e PROFILE=smoke counter-liveview.js
//
// Environment variables:
//   TARGETS          Comma-separated "connectHost|originHost" pairs, one per app node.
//                    connectHost: where k6 connects (use the node's PRIVATE IP from EC2).
//                    originHost:  the node's PHX_HOST (its Elastic IP), sent as the
//                                 Origin header so check_origin accepts the websocket.
//                    "host" alone uses the same value for both. Add ":port" if not 80.
//                    VUs are spread across the nodes round-robin.
//   PROFILE          smoke | step | full   (default: smoke)
//   VUS              Peak users for PROFILE=full (default 10000)
//   RAMP / HOLD      Ramp-up and hold durations for PROFILE=full (default 10m / 10m)
//   CLICK_INTERVAL   Average seconds between clicks per user, +/-50% jitter
//                    (default 5 for smoke, 60 otherwise). 0 = watch only, never click.
//   SESSION_SECONDS  Disconnect and come back as a new user after this long
//                    (default 0 = stay connected until the test ends).
//   LAG_SAMPLE       Fraction of received updates parsed to measure broadcast lag
//                    (default 1 for smoke, 0.02 otherwise). All updates are counted
//                    either way; parsing all of them at 10k users would overload k6.
//   DROP_LOG_EVERY   When a connected user is dropped by the server or network, every
//                    Nth VU prints a warning with the time (default 50: VU 1, 51, 101...).

import exec from 'k6/execution';
import { Counter, Rate, Trend } from 'k6/metrics';
import { setTimeout } from 'k6/timers';
import { loadPage, LiveViewSession } from './lib/liveview.js';

// ---------- configuration ----------

const PROFILE = (__ENV.PROFILE || 'smoke').toLowerCase();
const PEAK_VUS = parseInt(__ENV.VUS || '10000', 10);
const CLICK_INTERVAL = parseFloat(__ENV.CLICK_INTERVAL || (PROFILE === 'smoke' ? '5' : '60'));
const SESSION_SECONDS = parseFloat(__ENV.SESSION_SECONDS || '0');
const LAG_SAMPLE = parseFloat(__ENV.LAG_SAMPLE || (PROFILE === 'smoke' ? '1' : '0.02'));
const DROP_LOG_EVERY = Math.max(1, parseInt(__ENV.DROP_LOG_EVERY || '50', 10));

function parseTargets(raw) {
  if (!raw) {
    throw new Error("Set TARGETS, e.g. -e TARGETS='10.0.1.10|3.106.145.118' (see README.md)");
  }
  return raw
    .split(',')
    .map((s) => s.trim())
    .filter((s) => s.length > 0)
    .map((pair) => {
      const [connect, origin] = pair.split('|').map((s) => s.trim());
      const originHost = origin || connect;
      return {
        name: connect,
        httpBase: `http://${connect}`,
        wsBase: `ws://${connect}`,
        origin: `http://${originHost}`,
      };
    });
}

const TARGETS = parseTargets(__ENV.TARGETS);

const PROFILES = {
  // 10 users for 1 minute: checks the script works end to end. Cheap: run it from your Mac.
  smoke: {
    executor: 'constant-vus',
    vus: 10,
    duration: '1m',
  },
  // Steps up and holds at each level, to find where the server starts to struggle.
  step: {
    executor: 'ramping-vus',
    startVUs: 0,
    stages: [
      { duration: '1m', target: 500 },
      { duration: '2m', target: 500 },
      { duration: '1m', target: 1000 },
      { duration: '2m', target: 1000 },
      { duration: '2m', target: 2500 },
      { duration: '3m', target: 2500 },
      { duration: '2m', target: 5000 },
      { duration: '3m', target: 5000 },
      { duration: '1m', target: 0 },
    ],
    gracefulRampDown: '30s',
  },
  // The full run: ramp to VUS (10k), hold, ramp down.
  full: {
    executor: 'ramping-vus',
    startVUs: 0,
    stages: [
      { duration: __ENV.RAMP || '10m', target: PEAK_VUS },
      { duration: __ENV.HOLD || '10m', target: PEAK_VUS },
      { duration: '2m', target: 0 },
    ],
    gracefulRampDown: '30s',
  },
};

if (!PROFILES[PROFILE]) {
  throw new Error(`Unknown PROFILE "${PROFILE}". Use smoke, step or full.`);
}

export const options = {
  scenarios: {
    users: Object.assign({ gracefulStop: '30s' }, PROFILES[PROFILE]),
  },
  // Only the page GET needs its body (it overrides this per request).
  discardResponseBodies: true,
  setupTimeout: '60s',
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  thresholds: {
    http_req_failed: ['rate<0.01'],
    lv_page_failed: ['rate<0.01'],
    lv_join_failed: ['rate<0.01'],
    lv_join_duration: ['p(95)<2000'],
    lv_event_failed: ['rate<0.01'],
    lv_event_reply_duration: ['p(95)<1000'],
    lv_broadcast_lag: ['p(95)<2000'],
    lv_session_dropped: ['rate<0.01'],
  },
};

// ---------- metrics ----------

const pageFailed = new Rate('lv_page_failed'); // page GET failed or had no LiveView markup
const joinFailed = new Rate('lv_join_failed'); // websocket did not open, or join refused / timed out
const joinDuration = new Trend('lv_join_duration', true); // phx_join sent -> ok reply
const eventFailed = new Rate('lv_event_failed'); // click got an error reply
const eventReply = new Trend('lv_event_reply_duration', true); // click sent -> phx_reply
const broadcastLag = new Trend('lv_broadcast_lag', true); // server change timestamp -> update received here
const broadcasts = new Counter('lv_broadcasts_received'); // live updates (diffs) received
const clicks = new Counter('lv_clicks_sent');
const sessionDropped = new Rate('lv_session_dropped'); // joined session closed by server/network, not by us
const joinErrors = new Counter('lv_join_errors'); // tagged with the reason

// ---------- test ----------

// Fail fast (before ramping thousands of users) if a target is unreachable or
// not serving the LiveView.
export function setup() {
  for (const t of TARGETS) {
    const page = loadPage(t.httpBase, t.origin, { node: t.name });
    if (!page.ok) {
      exec.test.abort(`Target ${t.httpBase} is not ready: ${page.error}`);
    }
  }
  console.log(
    `profile=${PROFILE} targets=${TARGETS.map((t) => `${t.name}(origin ${t.origin})`).join(', ')} ` +
      `click_interval=${CLICK_INTERVAL}s session=${SESSION_SECONDS || 'until end'} lag_sample=${LAG_SAMPLE}`
  );
}

function sleepMs(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// Seconds -> ms with +/-50% jitter, so clicks don't arrive in lockstep.
function jittered(seconds) {
  return seconds * 1000 * (0.5 + Math.random());
}

export default async function () {
  const target = TARGETS[(exec.vu.idInTest - 1) % TARGETS.length];
  const tags = { node: target.name };

  const page = loadPage(target.httpBase, target.origin, tags);
  pageFailed.add(!page.ok, tags);
  if (!page.ok) {
    await sleepMs(1000 + Math.random() * 4000); // back off instead of hammering a struggling server
    return;
  }

  const ok = await runSession(target, page, tags);
  if (!ok) await sleepMs(1000 + Math.random() * 4000);
}

// Resolves when the websocket closes: true if the session joined, false otherwise.
function runSession(target, page, tags) {
  return new Promise((resolve) => {
    let joined = false;
    let joinedAt = 0;
    let joinRecorded = false;

    const recordJoin = (success, reason) => {
      if (joinRecorded) return;
      joinRecorded = true;
      joinFailed.add(!success, tags);
      if (!success) joinErrors.add(1, Object.assign({ reason }, tags));
    };

    const session = new LiveViewSession({
      wsBase: target.wsBase,
      originUrl: target.origin,
      page,
      tags,
      sampleRate: LAG_SAMPLE,
      handlers: {
        onJoin(ms) {
          joined = true;
          joinedAt = Date.now();
          recordJoin(true);
          joinDuration.add(ms, tags);
          scheduleClicks(session);
          if (SESSION_SECONDS > 0) session.after(SESSION_SECONDS * 1000, () => session.close());
        },
        onJoinError(reason) {
          recordJoin(false, String(reason));
        },
        onReply(kind, ms, ok) {
          eventReply.add(ms, Object.assign({ event: kind }, tags));
          eventFailed.add(!ok, tags);
        },
        onDiff() {
          broadcasts.add(1, tags);
        },
        onPush(name, body) {
          if (name === 'counter:point' && body && typeof body.time === 'number') {
            broadcastLag.add(Math.max(0, Date.now() - body.time), tags);
          }
        },
        onError() {
          // Reported through onClose / onJoinError; nothing extra to do here.
        },
        onClose(expected, code) {
          if (!joinRecorded) recordJoin(false, 'ws_closed_before_join');
          if (joined) {
            sessionDropped.add(!expected, tags);
            if (!expected) logDrop(target, joinedAt, code);
          }
          resolve(joined);
        },
      },
    });
  });
}

// When the server or network drops a connected user, print when it happened, so
// it can be matched against the app node's logs (journalctl -u counter -u nginx).
// Only every DROP_LOG_EVERY-th VU logs: an outage drops everyone at once, and
// 10k identical lines would bury the summary.
function logDrop(target, joinedAt, code) {
  if ((exec.vu.idInTest - 1) % DROP_LOG_EVERY !== 0) return;
  const after = ((Date.now() - joinedAt) / 1000).toFixed(1);
  console.warn(
    `session dropped at ${new Date().toISOString()} node=${target.name} vu=${exec.vu.idInTest} ` +
      `after ${after}s close_code=${code == null ? 'none' : code}`
  );
}

function scheduleClicks(session) {
  if (!(CLICK_INTERVAL > 0)) return;

  const next = () => {
    // 95% "+", 5% "-". "reset" is never clicked: it would make the count meaningless.
    const event = Math.random() < 0.95 ? 'increment' : 'decrement';
    if (session.click(event)) clicks.add(1);
    session.after(jittered(CLICK_INTERVAL), next);
  };

  session.after(jittered(CLICK_INTERVAL), next);
}
