// A minimal Phoenix LiveView client for k6.
//
// It speaks just enough of the Phoenix channel protocol (serializer vsn 2.0.0)
// to behave like a browser tab on the Counter dashboard: load the page, open
// the LiveView websocket, join the LiveView, send heartbeats and click events,
// and receive the diffs the server pushes.
//
// Wire format (vsn 2.0.0): every frame is a JSON array
//   [join_ref, ref, topic, event, payload]
// The join payload mirrors what phoenix_live_view.js sends; see
// deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js (View constructor
// and connectParams).

import http from 'k6/http';
import { parseHTML } from 'k6/html';
import { WebSocket } from 'k6/websockets';
import { setInterval, clearInterval, setTimeout, clearTimeout } from 'k6/timers';

export const SESSION_COOKIE = '_counter_key';
const PHOENIX_VSN = '2.0.0';
const HEARTBEAT_MS = 30000;

// Loads the LiveView page over HTTP and extracts what the websocket join needs.
// Returns { ok, res, csrf, id, session, static, cookie, error }.
export function loadPage(baseUrl, originUrl, tags) {
  const res = http.get(`${baseUrl}/`, {
    responseType: 'text',
    // Present ourselves as the public host, the way a browser would.
    headers: { Accept: 'text/html', Referer: `${originUrl}/` },
    tags: Object.assign({ name: 'GET /' }, tags),
    timeout: '30s',
  });

  if (res.status !== 200 || !res.body) {
    return { ok: false, res, error: `page status ${res.status}` };
  }

  const doc = parseHTML(res.body);
  const csrf = doc.find('meta[name="csrf-token"]').attr('content');
  const main = doc.find('[data-phx-main]').first();
  const id = main.attr('id');
  const session = main.attr('data-phx-session');
  const staticToken = main.attr('data-phx-static');

  const cookies = res.cookies[SESSION_COOKIE];
  const cookie = cookies && cookies.length > 0 ? cookies[0].value : null;

  if (!csrf || !id || !session || !cookie) {
    return { ok: false, res, error: 'LiveView markup or session cookie not found' };
  }

  return { ok: true, res, csrf, id, session, static: staticToken || '', cookie };
}

// One LiveView session over one websocket. Callbacks:
//   onJoin(durationMs)                     joined successfully
//   onJoinError(reason)                    join refused (stale/unauthorized/...) or timed out
//   onReply(kind, durationMs, ok)          reply to a click event
//   onDiff()                               any server diff arrived (cheap: not parsed)
//   onPush(event, payload)                 a push_event in a server diff (e.g. "counter:point");
//                                          only for the sampled fraction of diffs (sampleRate)
//   onClose(expected, code)                socket closed; expected=false means the server/network dropped us;
//                                          code is the websocket close code, if k6 reports one
//   onError(message)                       websocket error
export class LiveViewSession {
  // sampleRate: fraction of diffs to JSON-parse (0..1). With thousands of users,
  // every click fans out to everyone, and parsing every frame would make k6
  // itself the bottleneck. Replies and errors are always parsed.
  constructor({ wsBase, originUrl, page, tags, handlers, sampleRate = 1 }) {
    this.page = page;
    this.sampleRate = sampleRate;
    this.originUrl = originUrl;
    this.handlers = handlers || {};
    this.topic = `lv:${page.id}`;
    this.joinRef = '1';
    this.refSeq = 1;
    this.pending = {}; // ref -> { kind, sentAt }
    this.joined = false;
    this.closing = false;
    this.closed = false;
    this.timers = [];
    this.intervals = [];

    const query = `_csrf_token=${encodeURIComponent(page.csrf)}&vsn=${PHOENIX_VSN}`;
    this.url = `${wsBase}/live/websocket?${query}`;

    this.ws = new WebSocket(this.url, null, {
      headers: {
        Cookie: `${SESSION_COOKIE}=${page.cookie}`,
        // Phoenix check_origin compares this with the endpoint's url host (PHX_HOST).
        Origin: originUrl,
      },
      tags: Object.assign({ name: 'WS /live/websocket' }, tags),
    });

    this.ws.onopen = () => this._join();
    this.ws.onmessage = (e) => this._receive(e.data);
    this.ws.onerror = (e) => {
      if (this.handlers.onError) this.handlers.onError(e && e.error ? String(e.error) : 'websocket error');
    };
    this.ws.onclose = (e) => this._closed(e);
  }

  // Sends a phx-click event, e.g. click("increment").
  // Returns false if the session is not (or no longer) joined.
  click(event) {
    if (!this.joined || this.closing) return false;
    this._push(this.joinRef, this.topic, 'event', { type: 'click', event, value: { value: '' } }, event);
    return true;
  }

  // Runs fn every ms while the session is open.
  every(ms, fn) {
    const id = setInterval(fn, ms);
    this.intervals.push(id);
    return id;
  }

  // Runs fn once after ms, unless the session closes first.
  after(ms, fn) {
    const id = setTimeout(() => {
      this.timers = this.timers.filter((t) => t !== id);
      fn();
    }, ms);
    this.timers.push(id);
    return id;
  }

  close() {
    if (this.closing || this.closed) return;
    this.closing = true;
    this._clearTimers();
    try {
      this.ws.close();
    } catch (_) {
      // already closed
    }
  }

  // ---- internals ----

  _nextRef() {
    this.refSeq += 1;
    return String(this.refSeq);
  }

  _push(joinRef, topic, event, payload, kind) {
    const ref = this._nextRef();
    if (kind) this.pending[ref] = { kind, sentAt: Date.now() };
    this.ws.send(JSON.stringify([joinRef, ref, topic, event, payload]));
    return ref;
  }

  _join() {
    const payload = {
      url: `${this.originUrl}/`,
      params: { _csrf_token: this.page.csrf, _mounts: 0, _mount_attempts: 0 },
      session: this.page.session,
      static: this.page.static,
      sticky: false,
    };
    this.ws.send(JSON.stringify([this.joinRef, this.joinRef, this.topic, 'phx_join', payload]));
    this.pending[this.joinRef] = { kind: 'join', sentAt: Date.now() };

    // Phoenix closes idle sockets after 60s without a heartbeat.
    this.every(HEARTBEAT_MS, () => {
      if (!this.closing) this._push(null, 'phoenix', 'heartbeat', {}, null);
    });

    // Give up if the join is not answered in time.
    this.after(30000, () => {
      if (!this.joined && !this.closing) {
        delete this.pending[this.joinRef];
        if (this.handlers.onJoinError) this.handlers.onJoinError('timeout');
        this.close();
      }
    });
  }

  _receive(data) {
    // Server pushes look like [null,null,"lv:...","diff",{...}]. Count them all,
    // but only parse a sample.
    if (data.indexOf('"diff"') !== -1 && data.indexOf('"phx_reply"') === -1) {
      if (this.handlers.onDiff) this.handlers.onDiff();
      if (Math.random() >= this.sampleRate) return;
    }

    let msg;
    try {
      msg = JSON.parse(data);
    } catch (_) {
      return;
    }
    if (!Array.isArray(msg) || msg.length < 5) return;
    const [, ref, topic, event, payload] = msg;

    if (event === 'phx_reply') {
      const req = ref != null ? this.pending[ref] : null;
      if (!req) return; // heartbeat replies, etc.
      delete this.pending[ref];
      const ok = payload && payload.status === 'ok';
      const took = Date.now() - req.sentAt;

      if (req.kind === 'join') {
        if (ok) {
          this.joined = true;
          if (this.handlers.onJoin) this.handlers.onJoin(took);
        } else {
          const reason = payload && payload.response && payload.response.reason;
          if (this.handlers.onJoinError) this.handlers.onJoinError(reason || 'error');
          this.close();
        }
      } else if (this.handlers.onReply) {
        this.handlers.onReply(req.kind, took, ok);
      }
      return;
    }

    if (topic !== this.topic) return;

    if (event === 'diff') {
      // push_event/3 payloads ride along in the diff under "e": [[name, payload], ...]
      const events = payload && payload.e;
      if (Array.isArray(events) && this.handlers.onPush) {
        for (const [name, body] of events) this.handlers.onPush(name, body);
      }
    } else if (event === 'phx_error' || event === 'phx_close') {
      // The LiveView process crashed or was shut down (e.g. node going away).
      if (this.handlers.onError) this.handlers.onError(event);
      this.close();
    }
  }

  _closed(event) {
    const expected = this.closing;
    this.closed = true;
    this.closing = true;
    this._clearTimers();
    const code = event && event.code != null ? event.code : null;
    if (this.handlers.onClose) this.handlers.onClose(expected, code);
  }

  _clearTimers() {
    for (const id of this.intervals) clearInterval(id);
    for (const id of this.timers) clearTimeout(id);
    this.intervals = [];
    this.timers = [];
  }
}
