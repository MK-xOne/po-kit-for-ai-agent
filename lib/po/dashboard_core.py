"""po-kit: the logic of po-dashboard, with no display and no GTK.

Fetching, parsing, sorting, limiting, formatting and the neumorphic CSS live
here so tests can run them anywhere; bin/po-dashboard only draws the window.
Standard library only.
"""
import datetime
import hashlib
import http.client
import json
import math
import os
import subprocess
import sys
import re
import string
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

LAST = 10
PAGE = 50  # events Show all adds per Load more
INTERVAL_MS = 5000
# The Reports pane: time ranges (label, seconds), the default one, and the chart areas
# (placeholders until the charts exist) shown when the range holds events.
REPORT_RANGES = (("24 h", 86400), ("7 d", 7 * 86400), ("30 d", 30 * 86400))
REPORT_DEFAULT = 1
REPORT_CHARTS = ("Fail rate of gate runs", "First-try pass rate per agent", "Items closed per day, by project",
                 "Item cycle time per agent", "Failed legs by kind over time")
REPORT_EMPTY = "no events in this range"
REPORT_LIVE_SECONDS = 10 * 86400  # the kit's live window (po.toml [events] live_days, default 10); a longer range needs the archive
REPORT_NO_ARCHIVE = "older than the live window; archive not configured"
REPORT_LOADING_ARCHIVE = "loading the archive\u2026"
ARCHIVED_MARK = "archived"
URL_ENV = "PO_DASHBOARD_URL"
TEAM_URL_ENV = "PO_DASHBOARD_TEAM_URL"
DECISIONS_URL_ENV = "PO_DASHBOARD_DECISIONS_URL"
PROJECTS_URL_ENV = "PO_DASHBOARD_PROJECTS_URL"
ARCHIVE_URL_ENV = "PO_DASHBOARD_ARCHIVE_URL"
DECISIONS_FILTER_ENV = "PO_DASHBOARD_DECISIONS_FILTER"  # the saved Actions filter's file, instead of the default under the config dir
ANSWER_URL_ENV = "PO_DASHBOARD_ANSWER_URL"  # where to POST answers (v0.49); none = read-only Decisions
ANSWER_TOKEN_ENV = "PO_DASHBOARD_ANSWER_TOKEN"  # bearer token for the answer POST (v0.49), env only
INSTALL_DIR_ENV = "PO_DASHBOARD_INSTALL_DIR"  # where the builds named by `requires` sit on the viewer's machine (v0.69)
CLIENT = "po-dashboard"
TEAM_ORDER_ENV = "PO_DASHBOARD_TEAM_ORDER"  # the saved order's file, instead of the default under the config dir
FADE_SECONDS = 60
FADE_STEPS = 60  # one CSS class per step, po-fade-<n>: n steps of highlight left
FADE_AMOUNT = 0.25  # a new card starts 25% darker (lighter in the dark theme)
CUES = {"pass": "✔ pass", "fail": "✘ fail", "skip": "– skip"}  # check, cross, en dash
PROJECT_ACTIVE_MINUTES = 30  # the Projects light: active up to this age of the last event
PROJECT_IDLE_HOURS = 24  # idle up to this age, inactive beyond (and for no, unreadable or future time)
PROJECT_SKEW_MINUTES = 1  # a last_event this far ahead of the clock is still taken as now


class DashboardError(Exception):
    """A problem to show the user as one line."""


# ---- the URL and the fetch -------------------------------------------------


def resolve_url(arg, env=None):
    """--url wins over the environment; neither is an error (no default address)."""
    env = os.environ if env is None else env
    url = (arg or env.get(URL_ENV) or "").strip()
    if not url:
        raise DashboardError("no URL: pass --url <url> or set %s (for example the /events.json of a po serve)" % URL_ENV)
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        raise DashboardError("not an http(s) URL: %s" % url)
    return url


def resolve_team_url(arg, env=None):
    """--team-url wins over the environment; neither is None (no team feed, no default address).

    Besides http(s), a feed may be a file (file:// or a plain path), for a sample or a snapshot.
    """
    return resolve_feed_url(arg, TEAM_URL_ENV, env)


def resolve_decisions_url(arg, env=None):
    """--decisions-url wins over the environment; neither is None (no Decisions view, no default address)."""
    return resolve_feed_url(arg, DECISIONS_URL_ENV, env)


def resolve_projects_url(arg, env=None):
    """--projects-url wins over the environment; neither is None (no Projects feed, no default address)."""
    return resolve_feed_url(arg, PROJECTS_URL_ENV, env)


def resolve_archive_url(arg, env=None):
    """--archive-url wins over the environment; neither is None (no Archive button, no default address)."""
    return resolve_feed_url(arg, ARCHIVE_URL_ENV, env)


def resolve_feed_url(arg, env_name, env=None):
    """An optional feed: http(s), file:// or a plain path to a file; none is None."""
    env = os.environ if env is None else env
    url = (arg or env.get(env_name) or "").strip()
    if not url:
        return None
    parts = urllib.parse.urlsplit(url)
    if parts.scheme in ("http", "https") and parts.netloc:
        return url
    if parts.scheme == "file" and parts.path:
        return url
    if not parts.scheme and os.path.isfile(url):
        return "file://" + urllib.parse.quote(os.path.abspath(url))
    raise DashboardError("not an http(s) URL or a file: %s" % url)


def fetch(url, timeout=5):
    """The body of url as text. Raises DashboardError with a one-line reason."""
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:  # noqa: S310 (scheme checked in resolve_url)
            return r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        raise DashboardError("%s answered %d %s" % (url, e.code, e.reason))
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise DashboardError("cannot reach %s: %s" % (url, getattr(e, "reason", e)))


# ---- conditional, incremental feed fetches (v0.87) ---------------------------

SINCE_HEADER = "X-Po-Since"  # a server that takes ?since= says so on every answer: "full", or "partial" for a ?since= answer
FULL_EVERY = 60  # with ?since=, every 60th fetch (5 min at 5 s) is whole, so events that left the live window drop


class Feed:
    """One feed's fetch state: at most one fetch in flight, the ETag of the body last accepted, and
    whether the server takes ?since=. Gtk-free: the window calls start() on each tick."""

    def __init__(self, url):
        self.url = url
        self.etag = None
        self.since_ok = False
        self.fetches = 0
        self._busy = False
        self._lock = threading.Lock()

    @property
    def busy(self):
        return self._busy

    def begin(self):
        """True, and the feed is now in flight; False when a fetch is still running (skip this tick)."""
        with self._lock:
            if self._busy:
                return False
            self._busy = True
            return True

    def end(self):
        with self._lock:
            self._busy = False

    def start(self, target, *args):
        """Run target(*args) in a daemon thread unless a fetch of this feed is still in flight; True if started."""
        if not self.begin():
            return False

        def run():
            try:
                target(*args)
            finally:
                self.end()

        threading.Thread(target=run, daemon=True).start()
        return True

    def since_for(self, events):
        """The ?since= value for the next fetch: the newest event time held, or None for a whole fetch
        (the server does not take it, nothing held yet, or the FULL_EVERY-th fetch)."""
        if not self.since_ok or not events or self.fetches % FULL_EVERY == 0:
            return None
        return max((str(e.get("time") or "") for e in events), default="") or None

    def load(self, parse, since=None, timeout=5):
        """One fetch: (changed, data, partial). Sends If-None-Match with the ETag last accepted unless
        `since` is None and `since_ok` (a whole fetch against a server that takes ?since=); a 304
        is (False, None, False) and parse is not called. A 200 is (True, parse(body), partial), partial when the server answered a ?since= request with only the events since. Raises DashboardError."""
        url = feed_url_since(self.url, since) if since else self.url
        req = urllib.request.Request(url)
        self.fetches += 1
        if self.etag and not (since is None and self.since_ok):
            req.add_header("If-None-Match", self.etag)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 (scheme checked in resolve_url)
                text = r.read().decode("utf-8", "replace")
                etag = r.headers.get("ETag") if r.headers else None
                mode = ((r.headers.get(SINCE_HEADER) if r.headers else None) or "").strip().lower()
        except urllib.error.HTTPError as e:
            if e.code == 304:
                return False, None, False
            raise DashboardError("%s answered %d %s" % (url, e.code, e.reason))
        except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError) as e:
            raise DashboardError("cannot reach %s: %s" % (url, getattr(e, "reason", e)))
        data = parse(text)
        self.etag = etag or None
        self.since_ok = mode in ("full", "partial")
        return True, data, bool(since) and mode == "partial"


def feed_url_since(url, since):
    """url with ?since=<since> added (or &since= after an existing query)."""
    parts = urllib.parse.urlsplit(url)
    query = (parts.query + "&" if parts.query else "") + urllib.parse.urlencode({"since": since})
    return urllib.parse.urlunsplit(parts._replace(query=query))


def merge_since(held, new):
    """The events held plus those of a ?since= answer not held yet (same event_key counts once), in order."""
    keys = {event_key(e) for e in held or []}
    return list(held or []) + [e for e in new if event_key(e) not in keys]



def fetch_change(held, last_text, text, events, partial):
    """What one events fetch changes: (changed, the events to hold, the text to keep). A 304 has events None;
    a ?since= answer (partial) is merged into the events held; a whole feed changes when its text does."""
    if events is None:
        return False, held, last_text
    if partial:
        events = merge_since(held, events)
        changed = len(events) != len(held or [])
        return changed, events, (None if changed else last_text)  # after a merge the next whole fetch always redraws
    return text != last_text, events, text


# ---- when the Reports view redraws (v0.178) ----------------------------------

REPORTS_TICK_SECONDS = 60  # the range's window moves with the clock: one redraw a minute is enough


class ReportsRedraw:
    """Rebuilding every Reports chart is costly, so it happens only when it shows something new: its events
    changed, or the clock moved its window (the minute tick), and only while Reports is on screen. Hidden, it
    is marked dirty and redrawn once when it is shown. redraw() calls the real redraw; visible() says whether
    Reports is the view on screen. The other callers (range, variant, roster, archive) redraw directly."""

    def __init__(self, redraw, visible):
        self.redraw_fn, self.visible, self.dirty = redraw, visible, False

    def redraw(self):
        self.dirty = False
        self.redraw_fn()

    def fetched(self, changed):
        """An events fetch: a 304 or an unchanged feed draws nothing."""
        if changed:
            self.stale()

    def tick(self):
        """The minute clock (a GLib timeout callback: returns True to keep it)."""
        self.stale()
        return True

    def stale(self):
        if self.visible():
            self.redraw()
        else:
            self.dirty = True

    def shown(self):
        """Reports just came on screen: redraw once if anything moved while it was hidden."""
        if self.dirty and self.visible():
            self.redraw()


# ---- answering decisions (v0.49) --------------------------------------------


def resolve_answer_url(arg, env=None):
    """--answer-url wins over the environment; neither is None (read-only mode, no default). http(s) only."""
    env = os.environ if env is None else env
    url = (arg or env.get(ANSWER_URL_ENV) or "").strip()
    if not url:
        return None
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        raise DashboardError("not an http(s) URL: %s" % url)
    return url


def resolve_install_dir(arg, env=None):
    """--install-dir wins over the environment; neither is None (no Install command, no default guess).

    The directory must be an absolute path that a shell reads as written: no `<`, `>`, quote or whitespace.
    """
    env = os.environ if env is None else env
    path = (arg or env.get(INSTALL_DIR_ENV) or "").strip()
    if not path:
        return None
    if not _install_dir_ok(path):
        raise DashboardError("install_dir is not an absolute plain path: %s" % path)
    return path.rstrip("/") or "/"


def answer_id():
    """A lowercase dashed uuid4 (8-4-4-4-12 hex) for a new answer (made once per Send, kept with the draft)."""
    return str(uuid.uuid4())


def answer_body(entry, answer_id, option=None, text=None, result=None, step=None, note=None, kind=None, installed=None):
    """The POST body for answering a decision entry.

    One JSON object per answer, flat, null for fields the kind does not use:
    {answer_id, id, project, item, kind, option, text, result, step, note,
     answered_at, client, installed}. answer_id is made once per Send and kept with the
     draft, so Retry re-posts the same body. installed (v0.81) is the build on the viewer's machine for a
    look card ("<name> <ver-rel>", installed_build), else null. kind is given when entry is a display row (its
    shape is already decided; decision_shape of a row reads its requires=None as malformed).
    """
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {
        "answer_id": answer_id,
        "id": str(entry.get("id") or ""),
        "project": str(entry.get("project") or ""),
        "item": str(entry.get("item") or ""),
        "kind": kind or decision_shape(entry),
        "option": option,
        "text": text,
        "result": result,
        "step": step,
        "note": note,
        "answered_at": now,
        "client": CLIENT,
        "installed": installed,
    }


# Mirrors the receiver's MAX_TEXT: characters of the stripped text per answer field.
ANSWER_MAX_TEXT = 2000


def answer_counter(text):
    """The counter under an answer box: ("12 / 2000", over_limit), counting the stripped text."""
    n = len((text or "").strip())
    return ("%d / %d" % (n, ANSWER_MAX_TEXT), n > ANSWER_MAX_TEXT)


def option_has_description(option):
    """Whether a choice option carries a description line (non-blank text); none means nothing extra."""
    return bool((option.get("description") or "").strip())


def answer_ready(kind, picks):
    """Whether the draft in picks may be sent: the rule Send's sensitivity follows.

    choice: an option, or a write-in alone; action: Pass, or Failed with a step;
    unformatted: non-empty text. Text, note or write-in over ANSWER_MAX_TEXT is never ready
    (the box is not truncated, so nothing typed is lost).
    """
    for field in ("note", "text"):
        if len((picks.get(field) or "").strip()) > ANSWER_MAX_TEXT:
            return False
    if kind == "choice":
        return picks.get("choice") is not None or bool((picks.get("note") or "").strip())
    if kind == "action":
        return picks.get("result") == "Pass" or (picks.get("result") == "Failed" and picks.get("step") is not None)
    return bool((picks.get("text") or "").strip())


def answer_params(kind, picks):
    """The answer_body keyword fields for a draft: lowercase result, step only for failed, text trimmed, empty text null.

    The draft keeps the box's text as typed (spaces and all, so a rebuilt box shows it unchanged);
    the trim happens here, on the way out.
    """
    note = (picks.get("note") or "").strip() or None
    if kind == "choice":
        return {"option": picks.get("choice"), "text": note}
    if kind == "action":
        failed = picks.get("result") == "Failed"
        return {"result": "failed" if failed else "pass", "step": picks.get("step") if failed else None, "note": note}
    return {"text": (picks.get("text") or "").strip()}


WRONG_BUILD = "wrong build"  # the receiver's X-Reason on a 409 for a look answer from another build (v0.81)


def answer_state(status_code, reason="", host=None):
    """The display string for an answer POST response code.

    200/201 -> 'answered \\u00b7 sent' (muted, controls disabled); 409 -> 'already answered'
    (controls disabled), or 'not sent: wrong build' (with Retry) when reason is WRONG_BUILD;
    404 -> 'no longer waiting'; 401/403 -> 'refused by <host>: <code>' with a Retry button; anything else or no connection -> 'not sent: <reason>' with Retry.
    """
    if status_code in (200, 201):
        return "answered \u00b7 sent"
    if status_code == 409:
        return "not sent: " + WRONG_BUILD if reason == WRONG_BUILD else "already answered"
    if status_code == 404:
        return "no longer waiting"
    if status_code in (401, 403):
        return "refused by %s: %d" % (host or "?", status_code)
    if reason:
        return "not sent: " + str(reason)
    return "not sent"


def answer_needs_retry(state):
    """Whether an answer display string has a Retry button (refused or not sent)."""
    return state.startswith("refused by") or state.startswith("not sent")


def answer_state_class(state):
    """The CSS class for an answer display string."""
    if state == "answered \u00b7 sent":
        return "po-answered"
    if state == "already answered":
        return "po-already"
    return "po-fail"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


# The receiver reads the ask back from the relay and posts the ruling before it answers: two
# round trips, so a slow relay needs more than a few seconds (the POST runs in a worker thread).
ANSWER_TIMEOUT = 20


_REASON = re.compile(r"[a-z0-9][a-z0-9/ _-]{0,39}")


def answer_reason(err):
    """The text after 'not sent:' for an HTTP error: 'bad request (kind)' when the receiver names its reason class
    in an X-Reason header (a short lowercase word or two, nothing else is shown), else the status line's reason."""
    why = (err.headers.get("X-Reason") if err.headers else None) or ""
    why = why.strip()
    if _REASON.fullmatch(why):
        return "%s (%s)" % (str(err.reason).lower(), why)
    return err.reason


def post_answer(url, body, token=None):
    """POST the answer body as JSON to url. Returns the answer display string."""
    data = json.dumps(body).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    host = urllib.parse.urlsplit(url).netloc
    try:
        # no redirect handler: the bearer token is never forwarded, a redirect is an HTTPError (a failure)
        with urllib.request.build_opener(_NoRedirect).open(req, timeout=ANSWER_TIMEOUT) as r:
            return answer_state(r.status, host=host)
    except urllib.error.HTTPError as e:
        if e.code == 409:
            return answer_state(409, ((e.headers.get("X-Reason") if e.headers else None) or "").strip(), host=host)
        return answer_state(e.code, answer_reason(e), host=host)
    except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError) as e:
        return answer_state(0, str(getattr(e, "reason", e)))


# ---- parse, sort, limit ----------------------------------------------------


def parse_events(text):
    """A JSON array, or one JSON object per line. Raises DashboardError."""
    text = text.strip()
    if not text:
        return []
    try:
        data = json.loads(text)
        if isinstance(data, dict):
            data = [data]
    except ValueError:
        try:
            data = [json.loads(line) for line in text.splitlines() if line.strip()]
        except ValueError as e:
            raise DashboardError("not JSON: %s" % e)
    if not isinstance(data, list):
        raise DashboardError("expected a list of events")
    return [e for e in data if isinstance(e, dict)]


def sort_events(events):
    """Newest first; the sort is stable, so equal times keep the source order."""
    return sorted(events, key=lambda e: str(e.get("time") or ""), reverse=True)


def visible(events, show_all):
    events = sort_events(events)
    return events if show_all else events[:LAST]


def in_range(events, seconds, now=None):
    """The events whose time falls within the last `seconds` before now (default: the present); unreadable times are left out."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    lo = now - datetime.timedelta(seconds=seconds)
    out = []
    for e in events:
        t = parse_time(e.get("time"))
        if t is not None and lo <= t <= now:
            out.append(e)
    return out


# ---- formatting ------------------------------------------------------------


def local_time(iso, tz=None):
    """An ISO UTC time as 'YYYY-MM-DD HH:MM:SS' in tz (default: the local zone); unparseable text is kept."""
    try:
        d = datetime.datetime.fromisoformat(str(iso).replace("Z", "+00:00"))
    except ValueError:
        return str(iso or "")
    if d.tzinfo is None:
        d = d.replace(tzinfo=datetime.timezone.utc)
    return d.astimezone(tz).strftime("%Y-%m-%d %H:%M:%S")


MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")


def clock_text(when, now=None, tz=None):
    """The one time format of the dashboard (v0.142, web and desktop): `7:00 PM EST`, then ` Nov 30` when the day is
    not today (and ` 2027` when not this year), in tz (default: the viewer's zone). when and now are aware datetimes."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    t, today = when.astimezone(tz), now.astimezone(tz).date()
    zone = t.strftime("%Z") or t.strftime("%z")
    text = "%d:%02d %s %s" % (t.hour % 12 or 12, t.minute, "PM" if t.hour >= 12 else "AM", zone)
    if t.date() == today:
        return text
    return "%s %s %d" % (text, MONTHS[t.month - 1], t.day) + ("" if t.year == today.year else " %d" % t.year)


SLOW_ENV = "PO_SLOW_AFTER"  # seconds; a run over it is marked slow (po.toml [stamp] slow_after, default 300)
SLOW_DEFAULT = 300


def slow_after():
    raw = os.environ.get(SLOW_ENV, "")
    return int(raw) if raw.isascii() and raw.isdigit() else SLOW_DEFAULT  # digits only, as the manifest schema


def event_seconds(event):
    """The run's whole seconds, or None when the event has none (an older one: unknown, never 0)."""
    n = event.get("seconds")
    return n if isinstance(n, int) and not isinstance(n, bool) and n >= 0 else None


def took_text(n):
    """57s, 4m12s, 1h02m03s; - when unknown."""
    if n is None:
        return "-"
    if n >= 3600:
        return "%dh%02dm%02ds" % (n // 3600, n % 3600 // 60, n % 60)
    return "%dm%02ds" % (n // 60, n % 60) if n >= 60 else "%ds" % n


def legs_text(legs):
    if not isinstance(legs, list):
        return ""
    return " ".join(
        "%s:%s" % (l.get("name", "?"), l.get("result", "?")) if isinstance(l, dict) else str(l) for l in legs
    )


def note_text(event):
    """The note: the detail, then each failing leg's output tail and the log that holds the run's full output."""
    parts = [str(event.get("detail") or "")]
    legs = event.get("legs")
    for l in legs if isinstance(legs, list) else []:
        if isinstance(l, dict) and l.get("tail"):
            parts.append("leg %s, last lines:\n%s" % (l.get("name", "?"), l["tail"]))
    if event.get("log"):
        parts.append("full output: %s" % event["log"])
    return "\n\n".join(p for p in parts if p)


def result_class(result):
    r = str(result or "").lower()
    return r if r in CUES else "skip"


# The columns of a card, left to right: (row key, title, width in characters,
# widest before ellipsizing, grows with the window). Every card uses the same
# widths, so the fields line up; the note slot follows the last column.
COLUMNS = (
    ("result", "result", 7, 7, False),
    ("item", "item", 6, 6, False),
    ("project", "project", 6, 28, True),
    ("kind", "kind", 5, 5, False),
    ("legs", "checks", 10, 44, True),
    ("agent", "agent", 7, 7, False),
    ("took", "took", 7, 7, False),
    ("time", "time", 17, 17, False),
)
NOTE_ICONS = ("document-edit-symbolic", "text-x-generic-symbolic", "dialog-information-symbolic")
NOTE_FALLBACK = "\u270e"  # pencil, used when the icon theme has none of NOTE_ICONS


def row(event, tz=None):
    """One event as the strings a card shows. The result always carries a symbol and a word."""
    result = str(event.get("result") or "")
    cls = result_class(result)
    item = event.get("item")
    return {
        "item": "-" if item is None else str(item),
        "project": str(event.get("project") or ""),
        "kind": str(event.get("kind") or ""),
        "result": CUES[cls] if result.lower() in CUES else "– %s" % (result or "?"),
        "result_class": cls,
        "agent": str(event.get("agent") or ""),
        "took": took_text(event_seconds(event)),
        "slow": event_seconds(event) is not None and event_seconds(event) > slow_after(),
        "time": local_time(event.get("time"), tz),
        "legs": legs_text(event.get("legs")),
        "detail": note_text(event),
    }


def rows(events, show_all, tz=None, sort=None):
    return [row(e, tz) for e in sorted_events(visible(events, show_all), sort, tz)]


# ---- sortable columns ----------------------------------------------------------
# A sort is None (the default order) or (column key, descending). Clicking a header
# cycles that column ascending, descending, then back to None.


def natural_key(text):
    """Case-insensitive, with digit runs compared as numbers ('1.9' before '1.11')."""
    parts = re.split(r"(\d+)", str(text).lower())
    return tuple((0, int(p), "") if p.isdigit() else (1, 0, p) for p in parts if p != "")


def next_sort(current, key):
    """The sort after a click on column key: ascending, then descending, then none."""
    if current is None or current[0] != key:
        return (key, False)
    return (key, True) if not current[1] else None


def sort_mark(sort, key):
    """The arrow the header of column key shows: up ascending, down descending, '' when not the sorted column."""
    if sort is None or sort[0] != key:
        return ""
    return "\u25bc" if sort[1] else "\u25b2"


def sorted_events(events, sort, tz=None):
    """events ordered by the sort (stable); time by instant, not text; None keeps the order given."""
    if sort is None:
        return list(events)
    key, desc = sort
    if key == "time":
        def value(e):
            t = parse_time(e.get("time"))
            return (1, t.timestamp(), ()) if t else (0, 0.0, natural_key(e.get("time") or ""))
    elif key == "took":
        def value(e):
            n = event_seconds(e)
            return (0, 0) if n is None else (1, n)
    else:
        def value(e):
            return natural_key(row(e, tz)[key])
    return sorted(events, key=value, reverse=desc)


def check_lines(events, show_all=False, tz=None):
    """What the window would show, one ' | ' line per event (po-dashboard --check)."""
    return [" | ".join((r["item"], r["project"], r["kind"], r["result"], r["agent"], r["time"])) for r in rows(events, show_all, tz)]


# ---- the team view ---------------------------------------------------------


def parse_team(text):
    """The team feed: a JSON array of {agent, model?, state, now, owns[], free, limit_until?, usage?}. Raises DashboardError."""
    text = text.strip()
    if not text:
        return []
    try:
        data = json.loads(text)
    except ValueError as e:
        raise DashboardError("not JSON: %s" % e)
    if not isinstance(data, list):
        raise DashboardError("expected a list of agents")
    return [e for e in data if isinstance(e, dict)]


def _usage_part(value):
    """A 0-1 fraction as '37%', or None when it is not a number in that range."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 <= value <= 1:
        return None
    return "%d%%" % round(value * 100)


def team_usage(entry):
    """'5h 37% \u00b7 7d 12%' from usage {five_hour, seven_day}; only the parts present, '' when none."""
    usage = entry.get("usage")
    if not isinstance(usage, dict):
        return ""
    parts = [(label, _usage_part(usage.get(key))) for label, key in (("5h", "five_hour"), ("7d", "seven_day"))]
    return " \u00b7 ".join("%s %s" % (label, text) for label, text in parts if text)


def limit_text(entry, now=None, tz=None):
    """'LIMIT until 7:00 PM EST Nov 30' (clock_text) while limit_until is a time still ahead; '' otherwise."""
    until = parse_time(entry.get("limit_until"))
    now = now or datetime.datetime.now(datetime.timezone.utc)
    if until is None or until <= now:
        return ""
    return "LIMIT until " + clock_text(until, now, tz)


def team_shared_usage(rows):
    """The usage text every agent with one shows (one subscription), said once in the Team header (v0.142); ""
    when no agent has usage or the agents' usages differ (then each line keeps its own)."""
    seen = {r["usage"] for r in rows if r.get("usage")}
    return seen.pop() if len(seen) == 1 else ""


def team_status(rows, shared=None):
    """The Team header's status line: `13 agents`, then ` · subscription 5h 22% · 7d 64%` when one usage is shared."""
    shared = team_shared_usage(rows) if shared is None else shared
    return "%d agent%s" % (len(rows), "" if len(rows) == 1 else "s") + (" \u00b7 subscription " + shared if shared else "")


def team_row(entry, now=None, tz=None):
    """One agent as the strings a team line shows.

    status is one of OFF (kind 'off', the agent switched off: `inactive: true`, v0.173; wins over the rest, and
    a live limit is said after it: `OFF · LIMIT until <time>`), LIMIT until <time> (kind 'limit'), WORKING...
    (kind 'working'), FREE (kind 'free', the free flag), else the state as given (kind 'idle')."""
    state = str(entry.get("state") or "")
    owns = entry.get("owns")
    owns = [str(o) for o in owns] if isinstance(owns, list) else []
    now_item = entry.get("now")
    model = entry.get("model")
    working = state.strip().upper().startswith("WORKING")
    limit = limit_text(entry, now, tz)
    if entry.get("inactive") is True:
        kind, status = "off", OFF_BADGE + (" \u00b7 " + limit if limit else "")
    elif limit:
        kind, status = "limit", limit
    elif working:
        kind, status = "working", state
    elif entry.get("free"):
        kind, status = "free", "FREE"
    else:
        kind, status = "idle", state or "?"
    return {
        "agent": str(entry.get("agent") or "?"),
        "model": model.strip() if isinstance(model, str) else "",
        "status": status,
        "kind": kind,
        "usage": team_usage(entry),
        "now": "" if now_item in (None, "") else str(now_item),
        "owns": ", ".join(owns),
    }


# ---- the agent switch (v0.173) -------------------------------------------------
# An agent's `inactive` comes from the team feed (the agent switch file); its line's switch posts
# {answer_id, kind: agent-active, agent, active, answered_at, client} on the answer path (same URL and token).
AGENT_ACTIVE = "agent-active"
OFF_BADGE = "OFF"
AGENT_SWITCH_TARGET_PX = 32  # the switch and its word are one click target at least this tall (P1.10: 24 px)


def agent_active_body(agent, active, answer_id):
    """The POST body that switches an agent on (active True) or off."""
    return {
        "answer_id": answer_id,
        "kind": AGENT_ACTIVE,
        "agent": str(agent),
        "active": bool(active),
        "answered_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "client": CLIENT,
    }


def team_rows(entries, now=None, tz=None):
    return [team_row(e, now, tz) for e in entries]


TEAM_COLUMNS = ("agent", "model", "status", "now", "owns")


def sorted_team(entries, sort, now=None, tz=None):
    """Team entries ordered by the sort (stable); None keeps the order given (the viewer's saved order)."""
    if sort is None:
        return list(entries)
    key, desc = sort
    return sorted(entries, key=lambda e: natural_key(team_row(e, now, tz)[key]), reverse=desc)


def team_check_lines(entries, now=None, tz=None):
    """What the Team view would show, one ' | ' line per agent; a model follows the name after ' · '."""
    return [
        " | ".join(
            (r["agent"] + (" \u00b7 " + r["model"] if r["model"] else ""), r["status"] + (" (" + r["usage"] + ")" if r["usage"] else ""), "now: " + (r["now"] or "-"), "owns: " + (r["owns"] or "-"))
        )
        for r in team_rows(entries, now, tz)
    ]


def _team_display(entry, now=None, tz=None):
    """What one Team line shows, less the idle-minute text: the idle status ("idle 12 min") moves with the clock."""
    r = team_row(entry, now, tz)
    return (r["agent"], r["model"], r["kind"], "" if r["kind"] == "idle" else r["status"], r["usage"], r["now"], r["owns"])


def team_same(old, new, now=None, tz=None):
    """Whether a refresh brought the same Team view (v0.209): the same agents in the same order with the same
    model, kind, status, usage, now and owns. An idle agent's "idle 12 min" text is ignored, as it only moves
    with the clock; the line is then not rebuilt, its text is moved on in place."""
    if old is None or new is None or len(old) != len(new):
        return False
    return [_team_display(e, now, tz) for e in old] == [_team_display(e, now, tz) for e in new]


class TeamRedraw(ReportsRedraw):
    """The Team view's redraw gate (v0.209), the Reports one for Team: a changed feed redraws only while Team is on
    screen; hidden, it is marked dirty and redrawn once when Team is shown. visible() says whether Team is on screen."""


def team_arrived(app, text, team):
    """What Dashboard.on_team does with a Team fetch (v0.209, kept here so the tests drive it): a real change goes to
    the Team gate; a change of only the idle minutes moves the idle labels on in place; a changed roster redraws the
    Reports (v0.143). app holds the widgets and state (team, team_text, team_idle, team_redraw, team_error, ...)."""
    app.team_failed = False
    app.team_error.set_visible(False)
    if text != app.team_text:
        roster = {r.get("agent") for r in app.team}
        same = team_same(app.team if app.team_text is not None else None, team)
        app.team_text, app.team = text, team
        if same:  # only the idle minutes moved: no card is rebuilt, the idle texts move on (v0.209)
            rows = {r["agent"]: r for r in team_rows(team)}
            for agent, label in app.team_idle.items():
                if rows.get(agent, {}).get("kind") == "idle":
                    label.set_text(rows[agent]["status"])
        else:
            app.team_redraw.fetched(True)  # redraws now with Team on screen, else when it is shown
        if {r.get("agent") for r in team} != roster:
            app.redraw_reports()  # first-try counts only the roster's agents (v0.143)
    app.show_status()
    return False


# ---- the decisions view ----------------------------------------------------


def parse_decisions(text):
    """The decisions feed: a JSON array of {project, item, title, waiting_for, asked_at, thread_url?, kind?, id?, ...}. Raises DashboardError."""
    text = text.strip()
    if not text:
        return []
    try:
        data = json.loads(text)
    except ValueError as e:
        raise DashboardError("not JSON: %s" % e)
    if not isinstance(data, list):
        raise DashboardError("expected a list of decisions")
    return [e for e in data if isinstance(e, dict)]


_PROJECT_STATUSES_DOING = {"DOING", "PAUSED", "BLOCKED"}


def parse_projects(text):
    """The projects feed: a JSON array of {project, error?, last_event?, release?, items: [{item, title?, status, agents: [],
    released?, setup_open?, last_event?, idle_hours?, stamp?, last_stamp?}]}. Tolerant: a wrong-typed optional field reads as absent."""
    text = (text or "").strip()
    if not text:
        return []
    try:
        data = json.loads(text)
    except ValueError as e:
        raise DashboardError("not JSON: %s" % e)
    if not isinstance(data, list):
        raise DashboardError("expected a list of projects")
    out = []
    for entry in data:
        if not isinstance(entry, dict):
            continue
        items = entry.get("items")
        if not isinstance(items, list):
            items = []
        norm_items = []
        for it in items:
            if not isinstance(it, dict):
                continue
            agents = it.get("agents")
            if not isinstance(agents, list):
                agents = []
            agents = [str(a) for a in agents]
            title = it.get("title")
            if title is None:
                title = ""
            norm_items.append({
                "item": str(it.get("item") if it.get("item") is not None else ""),
                "title": str(title),
                "status": str(it.get("status") if it.get("status") is not None else ""),
                "agents": agents,
                "released": it.get("released") is True,
                "setup_open": setup_open(it),
                "last_event": it.get("last_event") if isinstance(it.get("last_event"), str) and it.get("last_event") else None,
                "idle_hours": idle_hours(it),
                "stamp": stamp_running(it),
                "last_stamp": last_stamp(it),
            })
        le = entry.get("last_event")
        if le is not None and not isinstance(le, str):
            le = str(le)
        out.append({
            "project": str(entry.get("project") if entry.get("project") is not None else ""),
            "last_event": le,
            "release": entry.get("release") if isinstance(entry.get("release"), str) and entry.get("release") else None,
            "items": norm_items,
            "error": " ".join(entry["error"].split()) if isinstance(entry.get("error"), str) and entry["error"].strip() else None,
            "active": entry["active"] if isinstance(entry.get("active"), bool) else None,
        })
    return out


def status_word(status):
    """The first word of a status, upper-cased, trailing punctuation stripped: `DONE (no change needed: x)` is DONE."""
    words = str(status or "").split()
    return words[0].rstrip(string.punctuation).upper() if words else ""


STALLED_IDLE_HOURS = 2  # a DOING item idle this many hours or more is stalled


def idle_hours(item):
    """The item's `idle_hours` (v0.130): a whole number of hours of at least 0; absent, null or unreadable = None."""
    n = (item or {}).get("idle_hours")
    if isinstance(n, bool) or not isinstance(n, (int, float)) or n != n or n < 0 or n == float("inf"):
        return None
    return int(n)


def idle_label(item):
    """(text, stalled) for a DOING item's idle time: `active` under 1 h, else `idle 3h`; stalled from 2 h. None when the
    feed gives no idle_hours."""
    n = idle_hours(item)
    if n is None:
        return None
    return ("active" if n < 1 else "idle %dh" % n, n >= STALLED_IDLE_HOURS)


def _whole_seconds(n):
    return isinstance(n, int) and not isinstance(n, bool) and n >= 0


def stamp_running(item):
    """The item's `stamp` (v0.248, as `po status --json` gives it): {leg, leg_seconds, total_seconds} of a stamp running
    when the feed was built; absent or unreadable = None."""
    st = (item or {}).get("stamp")
    if not isinstance(st, dict) or not isinstance(st.get("leg"), str) or not st["leg"].strip():
        return None
    if not _whole_seconds(st.get("leg_seconds")) or not _whole_seconds(st.get("total_seconds")):
        return None
    return {"leg": st["leg"].strip(), "leg_seconds": st["leg_seconds"], "total_seconds": st["total_seconds"]}


def last_stamp(item):
    """The item's `last_stamp` (v0.248): {seconds, leg, leg_seconds}, its newest finished stamp's time and slowest leg;
    absent or unreadable = None (unknown, never 0)."""
    st = (item or {}).get("last_stamp")
    if not isinstance(st, dict) or not isinstance(st.get("leg"), str) or not st["leg"].strip():
        return None
    if not _whole_seconds(st.get("seconds")) or not _whole_seconds(st.get("leg_seconds")):
        return None
    return {"seconds": st["seconds"], "leg": st["leg"].strip(), "leg_seconds": st["leg_seconds"]}


def minsec_text(n):
    """3m12s, 0m07s, 75m10s: the one shape of the stamp lines' times, as `po status` prints them."""
    return "%dm%02ds" % (n // 60, n % 60)


def stamp_running_text(st):
    """`stamp running: leg test 1m15s, total 3m20s`, the line `po status` prints; "" when no stamp runs. The times are
    as of the feed, not of now: the line never counts on its own."""
    st = stamp_running({"stamp": st})
    if st is None:
        return ""
    return "stamp running: leg %s %s, total %s" % (st["leg"], minsec_text(st["leg_seconds"]), minsec_text(st["total_seconds"]))


def last_stamp_text(st):
    """`last stamp: 4m12s (slowest leg test 3m10s)`, the line `po status` prints; "" when the item has none."""
    st = last_stamp({"last_stamp": st})
    if st is None:
        return ""
    return "last stamp: %s (slowest leg %s %s)" % (minsec_text(st["seconds"]), st["leg"], minsec_text(st["leg_seconds"]))


def stamp_lines(item):
    """The stamp lines of an open item's row, running first; [] when the feed gives neither fact."""
    return [t for t in (stamp_running_text((item or {}).get("stamp")), last_stamp_text((item or {}).get("last_stamp"))) if t]


def setup_open(item):
    """The item's open setup steps (v0.84 fills `setup_open`); absent or unreadable = 0, none open."""
    n = (item or {}).get("setup_open")
    return n if isinstance(n, int) and not isinstance(n, bool) and n > 0 else 0


def setup_badge(item):
    """The muted badge of an item with setup steps open: `setup 2 open`; None when none is open."""
    n = setup_open(item)
    return "setup %d open" % n if n else None


def project_setup_open(pr):
    """The open setup steps of all a project's items."""
    return sum(setup_open(it) for it in (pr or {}).get("items") or [])


def released_items(items):
    """The items that count as RELEASED, in feed order: status word DONE, `released` true and no setup step open."""
    return [it for it in items or [] if status_word((it or {}).get("status")) == "DONE"
            and (it or {}).get("released") is True and setup_open(it) == 0]


def item_word(item):
    """The word the Projects view shows and counts an item by: RELEASED for a released item, else its status word."""
    return "RELEASED" if released_items([item]) else status_word((item or {}).get("status"))


def release_label(pr):
    """The release next to a project's name: {text, muted}; `no release`, muted, when the feed gives none."""
    rel = (pr or {}).get("release")
    if isinstance(rel, str) and rel.strip():
        return {"text": rel.strip(), "muted": False}
    return {"text": "no release", "muted": True}


def project_counts(items):
    """todo, doing, done, released counts from a list of project items, by the word item_word gives."""
    todo = doing = done = released = 0
    for it in items or []:
        word = item_word(it)
        if word == "TODO":
            todo += 1
        elif word in _PROJECT_STATUSES_DOING:
            doing += 1
        elif word == "DONE":
            done += 1
        elif word == "RELEASED":
            released += 1
    return {"todo": todo, "doing": doing, "done": done, "released": released}


def counts_add_up(items):
    """The items whose word is in no filter; empty when All = TODO + DOING + DONE + RELEASED."""
    known = {"TODO", "DONE", "RELEASED"} | _PROJECT_STATUSES_DOING
    return [it for it in items or [] if item_word(it) not in known]


def not_in_filter_line(items):
    """The muted line `n not in a filter: <items>`, or "" when every item is in a filter."""
    lost = counts_add_up(items)
    if not lost:
        return ""
    return "%d not in a filter: %s" % (len(lost), ", ".join(str(it.get("item") or "?") for it in lost))


def project_light(last_event, now=None):
    """active/idle/inactive based on last_event age."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    dt = parse_time(last_event)
    if dt is None:
        return "inactive"
    if dt > now + datetime.timedelta(minutes=PROJECT_SKEW_MINUTES):
        return "inactive"
    age = max(0, (now - dt).total_seconds())
    if age <= PROJECT_ACTIVE_MINUTES * 60:
        return "active"
    if age <= PROJECT_IDLE_HOURS * 3600:
        return "idle"
    return "inactive"


def project_light_word(last_event, now=None, active=None):
    """The words beside a project's light (v0.142: the dot is never the only signal): `active` (an event in the last
    30 min), `idle 45 min` or `idle 3 h` (up to 24 h), `stalled 4 d` beyond, `no events` without a readable past time.
    A project switched off (active False) is not stalled: `last event 4 d ago`."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    light, dt = project_light(last_event, now), parse_time(last_event)
    if light == "active":
        return "active"
    if dt is None or dt > now + datetime.timedelta(minutes=PROJECT_SKEW_MINUTES):
        return "no events"
    age = (now - dt).total_seconds()
    if light == "idle":
        return "idle %d min" % (age // 60) if age < 3600 else "idle %d h" % (age // 3600)
    days = max(1, int(age // 86400))
    return "last event %d d ago" % days if active is False else "stalled %d d" % days


def filter_items(items, f):
    """All/TODO/DOING/DONE/RELEASED filter keeping feed order."""
    items = list(items or [])
    key = str(f).strip().lower() if f is not None else "all"
    if key in ("", "all"):
        return items
    if key == "doing":
        return [it for it in items if item_word(it) in _PROJECT_STATUSES_DOING]
    if key in ("todo", "done", "released"):
        return [it for it in items if item_word(it) == key.upper()]
    return items


def project_check_lines(projects, now=None):
    """One line per project for --check: name | light | todo/doing/done/released | release (or `no release`), then
    ` | setup open N` when N > 0 setup steps are open."""
    out = []
    for pr in projects:
        c = project_counts(pr["items"])
        setup = project_setup_open(pr)
        out.append("%s | %s | %d/%d/%d/%d | %s%s" % (pr["project"], project_light(pr["last_event"], now), c["todo"], c["doing"],
                                                   c["done"], c["released"], release_label(pr)["text"],
                                                   " | setup open %d" % setup if setup else ""))
        if pr.get("error"):
            out[-1] += " | feed error: %s" % pr["error"]
    return out


def project_card(pr, now=None):
    """What a Projects card shows: {name, light, counts, text, setup, error}; error is the feed's one-line error or None (the card greys and says `feed error`); text is the tooltip and accessible label, so the
    light is named in words as well as coloured; setup is the muted `setup open N` line ("" when none is open)."""
    light = project_light(pr.get("last_event"), now)
    counts = project_counts(pr.get("items"))
    name = str(pr.get("project", ""))
    release = release_label(pr)
    setup = project_setup_open(pr)
    setup_line = "setup open %d" % setup if setup else ""
    error = pr.get("error") or None
    text = "%s, %s, TODO %d, DOING %d, DONE %d, RELEASED %d, %s" % (name, light, counts["todo"], counts["doing"], counts["done"],
                                                                 counts["released"], release["text"])
    if error:
        text += ", feed error: %s" % error
    if setup_line:
        text += ", " + setup_line
    active = pr.get("active") if isinstance(pr.get("active"), bool) else None
    badge = INACTIVE_BADGE if active is False else ""
    if badge:
        text += ", " + INACTIVE_TEXT
    return {"name": name, "light": light, "word": project_light_word(pr.get("last_event"), now, active), "counts": counts,
            "text": text, "lost": not_in_filter_line(pr.get("items")),
            "release": release, "setup": setup_line, "error": error, "active": active, "badge": badge}


# ---- the project switch (v0.139) ----------------------------------------------
# A project's `active` comes from the projects feed (the project switch file); the card's switch posts
# {answer_id, kind: project-active, project, active, answered_at, client} on the answer path (same URL and token).
PROJECT_ACTIVE = "project-active"
INACTIVE_BADGE = "inactive"
INACTIVE_TEXT = "switched off (inactive): nothing new is opened"
SWITCH_HOLD_SECONDS = 180  # a switched card shows the new state this long while the (cached) feed catches up
SWITCH_TARGET_PX = 44  # the switch's touch area, and its line, are this tall; only the switch flips (v0.179, was the whole line)
SWITCH_NO_SINK = "read-only: no answer URL"  # the reason a switch is off without a sink, said on the card


def project_active_body(project, active, answer_id):
    """The POST body that switches a project on (active True) or off."""
    return {
        "answer_id": answer_id,
        "kind": PROJECT_ACTIVE,
        "project": str(project),
        "active": bool(active),
        "answered_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "client": CLIENT,
    }


def switch_state(status_code, reason="", host=None):
    """What the card says after a switch POST: "" when it went through (200/201), else why it did not."""
    if status_code in (200, 201):
        return ""
    if status_code in (401, 403):
        return "not switched: refused by %s: %d" % (host or "?", status_code)
    if status_code == 429:
        return "not switched: rate limit, try again in a moment"
    if reason:
        return "not switched: %s" % reason
    return "not switched" + (": status %d" % status_code if status_code else "")


def post_switch(url, body, token=None):
    """POST a switch body; returns switch_state's text ("" when switched)."""
    data = json.dumps(body).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    host = urllib.parse.urlsplit(url).netloc
    try:
        with urllib.request.build_opener(_NoRedirect).open(req, timeout=ANSWER_TIMEOUT) as r:
            return switch_state(r.status, host=host)
    except urllib.error.HTTPError as e:
        why = ((e.headers.get("X-Reason") if e.headers else None) or "").strip()
        return switch_state(e.code, why if _REASON.fullmatch(why) else e.reason, host=host)
    except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError) as e:
        return switch_state(0, str(getattr(e, "reason", e)))


def switch_shown(feed_active, pending, now):
    """The switch position a card shows: the pending one (a switch the feed does not show yet, until
    SWITCH_HOLD_SECONDS after it was sent), else the feed's. pending is (active, sent at) or None."""
    if pending is not None and now - pending[1] < SWITCH_HOLD_SECONDS and pending[0] != feed_active:
        return pending[0]
    return feed_active


def switch_settled(feed_active, pending, now):
    """Whether a pending switch can be dropped: the feed agrees, or its hold ran out."""
    return pending is None or pending[0] == feed_active or now - pending[1] >= SWITCH_HOLD_SECONDS


# ---- the release button (v0.140) ----------------------------------------------
# Each Projects card has a Release button: it ASKS (the answer kind `release-request`, {answer_id, kind, project,
# note, answered_at, client}, on the answer path, same URL and token); the receiver posts the ask in the project's
# channel for the PO. Nothing here tags, pushes or runs `po release`.
RELEASE_REQUEST = "release-request"
RELEASE_NOTE_MAX = 2000  # characters of the stripped note; the receiver refuses more (400 `note too long`)
RELEASE_SENT = "release asked \u00b7 sent"


def unreleased_done(items):
    """How many items are DONE (any DONE status word) and not released by the feed's `released` (po released's rule)."""
    return sum(1 for it in items or [] if isinstance(it, dict) and status_word(it.get("status")) == "DONE"
               and it.get("released") is not True)


def release_view(pr, sink=True):
    """What a card's Release button shows: {n, title, enabled, why}. title is the confirm dialog's first line,
    `Release <project>: N DONE items since <last release>` (`since the start (no release yet)` without one); the
    button is off, saying why, when N is 0 or there is no answer sink. An inactive project releases like any other."""
    name = str((pr or {}).get("project", ""))
    n = unreleased_done((pr or {}).get("items"))
    rel = (pr or {}).get("release")
    since = rel.strip() if isinstance(rel, str) and rel.strip() else "the start (no release yet)"
    title = "Release %s: %d DONE item%s since %s" % (name, n, "" if n == 1 else "s", since)
    why = ""
    if not sink:
        why = SWITCH_NO_SINK
    elif n == 0:
        why = "nothing to release: no DONE item since %s" % since
    return {"n": n, "title": title, "enabled": not why, "why": why}


def release_counter(note):
    """The counter under the note box: ("12 / 2000", over_limit), counting the stripped note."""
    n = len((note or "").strip())
    return ("%d / %d" % (n, RELEASE_NOTE_MAX), n > RELEASE_NOTE_MAX)


def release_body(project, note, answer_id):
    """The POST body that asks for a release; the note goes as typed (the receiver strips its ends only)."""
    return {
        "answer_id": answer_id,
        "kind": RELEASE_REQUEST,
        "project": str(project),
        "note": str(note or ""),
        "answered_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "client": CLIENT,
    }


def release_state(status_code, reason="", host=None):
    """What the dialog or card says after a release POST: RELEASE_SENT for 200/201, else `not sent: <why>`."""
    if status_code in (200, 201):
        return RELEASE_SENT
    if status_code in (401, 403):
        return "not sent: refused by %s: %d" % (host or "?", status_code)
    if status_code == 429:
        return "not sent: rate limit, try again in a moment"
    if reason:
        return "not sent: %s" % reason
    return "not sent" + (": status %d" % status_code if status_code else "")


def post_release(url, body, token=None):
    """POST a release body; returns release_state's text."""
    # not ASCII-escaped: a note at the limit stays well under the receiver's body cap
    data = json.dumps(body, ensure_ascii=False).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    host = urllib.parse.urlsplit(url).netloc
    try:
        with urllib.request.build_opener(_NoRedirect).open(req, timeout=ANSWER_TIMEOUT) as r:
            return release_state(r.status, host=host)
    except urllib.error.HTTPError as e:
        why = ((e.headers.get("X-Reason") if e.headers else None) or "").strip()
        return release_state(e.code, why if _REASON.fullmatch(why) else e.reason, host=host)
    except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError) as e:
        return release_state(0, str(getattr(e, "reason", e)))


def load_projects(url, last=None, feed=None):
    """(projects, note) from the feed; a failed fetch keeps `last` and the note says so (note is "" when fine).
    With a Feed (v0.87) the fetch is conditional: a 304 keeps `last`."""
    try:
        if feed is not None:
            changed, projects, _ = feed.load(parse_projects)
            return (projects if changed else last), ""
        return parse_projects(fetch(url)), ""
    except DashboardError as e:
        return last, "%s (showing the last projects data)" % e if last is not None else str(e)


STALL_LOG_ENV = "PO_DASHBOARD_STALL_LOG"  # v0.208: a main-loop stall log, written only when this names a file
STALL_BEAT_MS = 50
STALL_OVER_MS = 150
STALL_CALLBACKS = ("tick", "fade_tick", "on_data", "on_team", "on_decisions", "on_projects", "redraw", "apply_css",
                   "redraw_team", "redraw_decisions", "redraw_projects", "redraw_reports", "log_memory")


class StallProbe:
    """A main-loop stall probe (v0.208). The window wraps its callbacks with wrap(name, fn) and calls beat()
    every STALL_BEAT_MS; two beats more than STALL_OVER_MS apart log "stall <ms> ms after <name>", naming
    the wrapped callback that ran last before the gap and those that ran long in it. Gtk-free; off without a path."""

    def __init__(self, path, clock=None, now=None):
        self.path = path
        self.clock = clock or time.monotonic
        self.now = now or (lambda: datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
        self.last = None  # the monotonic time of the last beat
        self.after = "start"  # the wrapped callback that ran last
        self.ran = []  # "<name> <ms>" of each wrapped callback since the last beat that ran 10 ms or more
        self.click_at = None  # v0.209: the monotonic time of a click not yet followed by a frame
        self.frame_at = None  # the time of the last frame tick, None while unmapped or suspended
        self.mapped, self.suspended = None, False

    @classmethod
    def from_env(cls, env=None, **kw):
        """A probe when PO_DASHBOARD_STALL_LOG names a file, else None (nothing is ever written)."""
        env = os.environ if env is None else env
        path = (env.get(STALL_LOG_ENV) or "").strip()
        return cls(path, **kw) if path else None

    def wrap(self, name, fn):
        def run(*args, **kwargs):
            t0 = self.clock()
            try:
                return fn(*args, **kwargs)
            finally:
                ms = round((self.clock() - t0) * 1000)
                self.after = name
                if ms >= 10:
                    self.ran.append("%s %d" % (name, ms))
        run.__name__ = getattr(fn, "__name__", name)
        return run

    def beat(self):
        """The GLib timeout: one check, and keep going."""
        self.check()
        return True

    def check(self):
        """One probe tick: the line logged, or None. The line lists the wrapped callbacks that ran 10 ms or more in the gap, inner ones first; a gap they
        do not account for was spent outside them (GTK layout and drawing, the Python GC, a paused process)."""
        t = self.clock()
        line = None
        if self.last is not None:
            gap = round((t - self.last) * 1000)
            if gap > STALL_OVER_MS:
                line = "%s stall %d ms after %s (ran: %s)" % (self.now(), gap, self.after, ", ".join(self.ran) or "none over 10 ms")
                self.write(line)
        self.last = t
        self.ran = []
        return line

    def note(self, text):
        """A plain line (the window's focus changes), so the log shows when the click came."""
        self.write("%s %s" % (self.now(), text))

    def started(self, pid, build):
        """The first line of a window: which process (and which build of the dashboard) wrote this log."""
        self.note("start %d %s" % (pid, build))

    def click(self):
        """A click on the window (capture phase): the next frame tick says how long the window took to paint."""
        self.click_at = self.clock()
        self.note("click")

    def frame(self):
        """One frame-clock tick (add_tick_callback; returns True to keep it): logs "frame <ms> ms after click" for
        the first frame after a click, and "frame gap <ms>" when two ticks are over STALL_OVER_MS apart while the
        window is mapped and not suspended."""
        t = self.clock()
        if self.click_at is not None:
            self.note("frame %d ms after click" % round((t - self.click_at) * 1000))
            self.click_at = None
        if self.frame_at is not None and self.mapped is not False and not self.suspended:
            gap = round((t - self.frame_at) * 1000)
            if gap > STALL_OVER_MS:
                self.note("frame gap %d" % gap)
        self.frame_at = t
        return True

    def set_mapped(self, mapped):
        """The window was mapped or unmapped: a change is a line; no frame gap is counted across it."""
        mapped = bool(mapped)
        if mapped != self.mapped:
            self.mapped = mapped
            self.frame_at = None
            self.note("mapped %d" % mapped)

    def set_suspended(self, suspended):
        """The toplevel was suspended (the compositor stopped asking for frames) or resumed: a change is a line."""
        suspended = bool(suspended)
        if suspended != self.suspended:
            self.suspended = suspended
            self.frame_at = None
            self.note("suspended %d" % suspended)

    def write(self, line):
        try:
            d = os.path.dirname(self.path)
            if d:
                os.makedirs(d, exist_ok=True)
            with open(self.path, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError:
            pass


def build_id():
    """A short id of this build of the dashboard (12 hex of the sha256 of its two sources), or "?" when unreadable."""
    here = os.path.dirname(os.path.realpath(__file__))
    h = hashlib.sha256()
    try:
        for path in (os.path.join(here, "dashboard_core.py"), os.path.join(here, "..", "..", "bin", "po-dashboard")):
            with open(path, "rb") as f:
                h.update(f.read())
    except OSError:
        return "?"
    return h.hexdigest()[:12]


def memory_log_path(env=None):
    """$XDG_STATE_HOME (default ~/.local/state)/po-dashboard/memory.log."""
    env = os.environ if env is None else env
    base = (env.get("XDG_STATE_HOME") or "").strip()
    if not base or not os.path.isabs(base):
        base = os.path.join(os.path.expanduser("~"), ".local", "state")
    return os.path.join(base, "po-dashboard", "memory.log")


def process_rss_mb():
    """Process RSS in MB from /proc/self/status, or None when unavailable."""
    try:
        with open("/proc/self/status", encoding="utf-8") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) // 1024
    except (OSError, ValueError, IndexError):
        return None
    return None


def memory_log_line(ts, rss_mb, events, cards, seen, born):
    """One memory-log line: ISO time, RSS MB (or ?), events held, cards on screen, len(seen), len(born)."""
    rss = "%d" % rss_mb if rss_mb is not None else "?"
    return "%s  %sMB  %d events  %d cards  seen=%d  born=%d" % (ts, rss, events, cards, seen, born)


def memory_log_append(path, line, cap=1024 * 1024):
    """Append line to path, dropping the oldest half when over cap. Returns True on success.

    A failure to write is swallowed after one stderr note.
    """
    try:
        try:
            with open(path, encoding="utf-8") as f:
                data = f.read()
        except FileNotFoundError:
            data = ""
        new = data + ("" if data.endswith("\n") or not data else "\n") + line + "\n"
        encoded = new.encode("utf-8")
        if len(encoded) > cap:
            lines = new.splitlines(keepends=True)
            half = len(lines) // 2
            new = "".join(lines[half:])
            if not new.endswith("\n"):
                new += "\n"
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(new)
        return True
    except OSError as e:
        sys.stderr.write("po-dashboard: cannot write memory log: %s\n" % e)
        return False


def parse_time(iso):
    """An ISO time as an aware datetime (no zone = UTC), or None when it is not one."""
    if not isinstance(iso, str) or not iso.strip():
        return None
    try:
        d = datetime.datetime.fromisoformat(iso.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    return d if d.tzinfo else d.replace(tzinfo=datetime.timezone.utc)


DECISION_KINDS = ("choice", "action")
DECISION_GROUP = {"choice": 0, "action": 1, "unformatted": 2, "legacy": 2}  # the order of the groups in the view
DECISION_BADGE = {"choice": "Choice", "action": "Action", "unformatted": "unformatted", "legacy": ""}


def _text(value):
    return isinstance(value, str) and bool(value.strip())


def _optional_text(value):
    return value is None or isinstance(value, str)


def decision_shape(entry):
    """'choice', 'action', 'unformatted' (a kind that is unknown or an entry missing its id or a field) or 'legacy' (no kind)."""
    if "kind" not in entry:
        return "legacy"
    kind = entry.get("kind")
    if kind not in DECISION_KINDS or not _text(entry.get("id")):
        return "unformatted"
    if kind == "choice":
        options = entry.get("options")
        if not _text(entry.get("question")) or not isinstance(options, list) or len(options) < 2:
            return "unformatted"
        for o in options:
            if not isinstance(o, dict) or not _text(o.get("label")) or not _optional_text(o.get("description")) \
                    or not isinstance(o.get("recommended", False), bool):
                return "unformatted"
        if sum(1 for o in options if o.get("recommended")) > 1:
            return "unformatted"
        return "choice"
    steps = entry.get("steps")
    if not _text(entry.get("machine")) or not _text(entry.get("done_when")) or not isinstance(steps, list) or not steps:
        return "unformatted"
    for st in steps:
        if not isinstance(st, dict) or not _text(st.get("text")) or not _optional_text(st.get("command")):
            return "unformatted"
    if "requires" in entry and requires_of(entry) is None:
        return "unformatted"
    if card_rule_problems(entry):
        return "unformatted"
    return "action"


def sort_decisions(entries):
    """Choices, then Actions, then unformatted and legacy; inside a group oldest asked first (an entry without a
    readable asked_at last); the sort is stable."""
    far = datetime.datetime.max.replace(tzinfo=datetime.timezone.utc)
    return sorted(entries, key=lambda e: (DECISION_GROUP[decision_shape(e)], parse_time(e.get("asked_at")) or far))


def ago(then, now):
    """How long ago then was, as '5m ago', '3h ago', '2d ago'; under a minute (or ahead) is 'just now'."""
    secs = int((now - then).total_seconds())
    if secs < 60:
        return "just now"
    for size, unit in ((86400, "d"), (3600, "h"), (60, "m")):
        if secs >= size:
            return "%d%s ago" % (secs // size, unit)


def short_title(text, limit=80):
    """A title shortened to at most `limit` characters (default 80)."""
    s = str(text if text is not None else "")
    return s[:limit]


def decision_row(entry, now=None, tz=None):
    """One decision as the strings a line shows; asked is relative to now, asked_local the local time."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    asked = parse_time(entry.get("asked_at"))
    url = entry.get("thread_url")
    item = entry.get("item")
    asked_by = entry.get("asked_by")
    kind = decision_shape(entry)
    row = {
        "kind": kind,
        "id": str(entry.get("id") or "") if kind != "legacy" else "",
        "project": str(entry.get("project") or ""),
        "item": "-" if item in (None, "") else str(item),
        "title": short_title(entry.get("title"), 80),
        "waiting_for": str(entry.get("waiting_for") or "?"),
        "asked": ago(asked, now) if asked else str(entry.get("asked_at") or "?"),
        "asked_local": local_time(entry.get("asked_at"), tz) if asked else "",
        "thread_url": url.strip() if isinstance(url, str) else "",
        "asked_by": asked_by.strip() if isinstance(asked_by, str) else "",
    }
    if kind == "choice":
        row["question"] = entry["question"].strip()
        row["options"] = [{"label": o["label"].strip(), "description": (o.get("description") or "").strip(),
                           "recommended": bool(o.get("recommended"))} for o in entry["options"]]
    elif kind == "action":
        row["machine"] = entry["machine"].strip()
        row["steps"] = [{"n": i + 1, "text": st["text"].strip(), "command": (st.get("command") or "").strip()}
                        for i, st in enumerate(entry["steps"])]
        row["done_when"] = entry["done_when"].strip()
        row["requires"] = requires_of(entry)
        ok, line = look_ready(entry, tz, now)
        row["ready"] = line if ok else ""
        fx = entry.get("fixtures") if isinstance(entry.get("fixtures"), list) else []
        row["fixtures"] = [{"name": f["name"].strip(), "present": f.get("present") is True}
                           for f in fx if isinstance(f, dict) and _text(f.get("name"))]
        row["snapshot"] = entry["snapshot"].strip() if _text(entry.get("snapshot")) else ""
        for st, src in zip(row["steps"], entry["steps"]):
            st["expect"] = src["expect"].strip() if _text(src.get("expect")) else ""
    return row


THREAD_LINK_TEXT = "Open thread"  # every decision card's link to its thread, on the web page too (v0.141)
NO_THREAD_TEXT = "no thread link in the feed"  # what a card without one says instead, on both screens


# Schemes a thread link may never have: they run code, show local data or are the browser's own (v0.141).
LINK_BLOCKED_SCHEMES = ("javascript", "vbscript", "data", "file", "blob", "about", "filesystem", "view-source", "chrome",
                        "resource", "jar")


def thread_link(url):
    """url trimmed when a decision card may link it (v0.141), else "": http(s) with a host, or a chat app's own deep
    link (`<scheme>://...`, letters only in the scheme) whose scheme is not in LINK_BLOCKED_SCHEMES."""
    u = url.strip() if isinstance(url, str) else ""
    m = re.match(r"([A-Za-z][A-Za-z0-9+.-]*)://(.)", u)
    scheme = m.group(1).lower() if m else ""
    if scheme in ("http", "https"):
        return u if urllib.parse.urlsplit(u).netloc else ""
    return u if scheme.isalpha() and scheme not in LINK_BLOCKED_SCHEMES and not re.search(r"\s", u) else ""


def thread_link_markup(url):
    """The Pango markup of a decision card's thread link (v0.141): THREAD_LINK_TEXT linking to url, or "" when
    thread_link refuses it. The URL is escaped for the attribute."""
    u = thread_link(url)
    if not u:
        return ""
    esc = u.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;").replace("'", "&apos;")
    return '<a href="%s">%s</a>' % (esc, THREAD_LINK_TEXT)


def decision_rows(entries, now=None, tz=None):
    return [decision_row(e, now, tz) for e in sort_decisions(entries)]


# ---- the build an action card needs, and the Install block (v0.69) -----------
# An action card names its build with `requires`; the dashboard, never the agent, writes the
# install command from the viewer's install_dir. One Install block per project.

_PACKAGE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+:@=,-]*")  # a plain file name a shell reads as written
_SHA256 = re.compile(r"[0-9a-f]{64}")
_INSTALL_DIR = re.compile(r"/[A-Za-z0-9._+:@=,/-]*")
INSTALL_UNSET = "set install_dir"


def _install_dir_ok(path):
    return isinstance(path, str) and _INSTALL_DIR.fullmatch(path) is not None


def requires_of(entry):
    """The entry's `requires` as {package, sha256}, or None when it is absent or malformed: `package` a plain
    file name (no `/`, no `<`, no whitespace or shell character), `sha256` 64 lowercase hex."""
    req = entry.get("requires")
    if not isinstance(req, dict):
        return None
    package, sha = req.get("package"), req.get("sha256")
    if not isinstance(package, str) or _PACKAGE.fullmatch(package) is None:
        return None
    if not isinstance(sha, str) or _SHA256.fullmatch(sha) is None:
        return None
    return {"package": package, "sha256": sha}


def install_commands(install_dir, requires):
    """(sha256 check, install) for a build, every path full and nothing to fill in; None when install_dir is not an
    absolute plain path or requires is malformed. The check feeds `<sha256>  <package>` on stdin with a here-string."""
    req = requires_of({"requires": requires})
    if req is None or not _install_dir_ok(install_dir):
        return None
    d = install_dir.rstrip("/") or "/"
    check = "cd %s && sha256sum -c <<< '%s  %s'" % (d, req["sha256"], req["package"])
    return check, "sudo pacman -U %s/%s" % (d.rstrip("/"), req["package"])


def install_mismatch(requires):
    """The mark on a card whose build is not the one in its project's Install block."""
    return "needs %s: install it first" % requires["package"]


def install_plan(entries, install_dir):
    """{project: block} for the action entries that carry `requires`; block = {package, sha256, commands, note,
    mismatched}. The newest asked card's build is the block; commands are None (note `set install_dir`) when
    install_dir is unset; mismatched maps the decision_key of each card whose build differs to its mark, so one
    project never gets two blocks."""
    far = datetime.datetime.min.replace(tzinfo=datetime.timezone.utc)
    cards = [(e, requires_of(e)) for e in entries if decision_shape(e) == "action" and requires_of(e)]
    newest = {}
    for e, req in cards:
        project, when = str(e.get("project") or ""), parse_time(e.get("asked_at")) or far
        if project not in newest or when >= newest[project][0]:
            newest[project] = (when, req)
    plan = {}
    for project, (_when, req) in newest.items():
        commands = install_commands(install_dir, req) if install_dir else None
        plan[project] = dict(req, commands=commands, note="" if commands else INSTALL_UNSET, mismatched={})
    for e, req in cards:
        block = plan[str(e.get("project") or "")]
        if req != {"package": block["package"], "sha256": block["sha256"]}:
            block["mismatched"][decision_key(e)] = install_mismatch(req)
    return plan


def install_check_lines(entries, install_dir):
    """What the Install blocks would show, for --check: per project the package, then each command or the note,
    then one line per card whose build differs."""
    out = []
    for project, b in install_plan(entries, install_dir).items():
        out.append("install | %s | %s" % (project, b["package"]))
        out.extend("install | %s | %s" % (project, cmd) for cmd in b["commands"] or (b["note"],))
        out.extend("install | %s | %s | %s" % (project, item, mark) for (_p, item), mark in b["mismatched"].items())
    return out


# ---- look cards: shown only when ready (v0.81) ---------------------------------
# A look card is an action with `requires`. The asker posts `checked_by`, `check_sha256`, `fixtures` and an
# `expect` per step; the feed adds what only the viewer's machine can see (`ready`, each fixture's `present`,
# `snapshot`). A look card that is not ready is held: never shown.

_PKG_NVR = re.compile(r"(.+)-([^-]+)-([^-]+)-([^-]+)\.pkg\.tar\.[a-z0-9]+")
FIXTURE_KINDS = ("path", "url")
VAGUE = ("the page", "somewhere", "as usual", "etc", "and so on", "if needed", "try", "some", "whatever",
         "check that it works")
VAGUE_RE = re.compile(r"(?<![\w/.-])(%s)(?![\w/-])" % "|".join(re.escape(v) for v in VAGUE), re.I)
_QUOTED = re.compile(r"(?<!\w)'[^']+'(?!\w)|\"[^\"]+\"|`[^`]+`")
STEP_MIN = 12  # characters: a shorter step text says too little to follow
FIXTURES_MAX, FIXTURE_NAME_MAX = 20, 60


def package_nvr(filename):
    """(name, "ver-rel") of a package file name `name-ver-rel-arch.pkg.tar.<ext>`, or None."""
    if not isinstance(filename, str) or _PACKAGE.fullmatch(filename) is None:
        return None
    m = _PKG_NVR.fullmatch(filename)
    return (m.group(1), "%s-%s" % (m.group(2), m.group(3))) if m else None


def installed_build(requires, run=None):
    """The build installed on this machine for the card's package, as `pacman -Q` prints it ("<name> <ver-rel>"),
    or None when the package name is unreadable or pacman is absent or does not know it. run is subprocess.run."""
    nvr = package_nvr((requires or {}).get("package")) if isinstance(requires, dict) else None
    if nvr is None:
        return None
    run = run or subprocess.run
    try:
        p = run(["pacman", "-Q", nvr[0]], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    out = (p.stdout or "").strip()
    return out if p.returncode == 0 and re.fullmatch(r"\S+ \S+", out) else None


def is_look(entry):
    """Whether the entry is a look card: a well-formed action naming its build."""
    return decision_shape(entry) == "action" and requires_of(entry) is not None


def step_problems(steps):
    """Why the steps are not concrete enough for the owner to follow, one reason per problem; empty when fine.
    Each step needs an `expect` (what the owner should see), a text of at least STEP_MIN characters, and no vague
    phrase (VAGUE) unless it names its target in quotes or backticks."""
    out = []
    if not isinstance(steps, list) or not steps:
        return ["no steps"]
    for i, st in enumerate(steps, 1):
        if not isinstance(st, dict):
            out.append("step %d is not an object" % i)
            continue
        text = st.get("text") if isinstance(st.get("text"), str) else ""
        if not _text(st.get("expect")):
            out.append("step %d has no expect (what the owner should see)" % i)
        if len(text.strip()) < STEP_MIN:
            out.append("step %d is too short to follow" % i)
        hit = VAGUE_RE.search(text)
        if hit and not _QUOTED.search(text):
            out.append("step %d is vague (%r): say exactly where to click or what to type" % (i, hit.group(1).lower()))
    return out


def _chains(s):
    if not isinstance(s, str):
        return False
    if "\n" in s:
        return True
    in_single = in_double = in_backtick = False
    i = 0
    n = len(s)
    while i < n:
        c = s[i]
        if in_single:
            if c == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            if c == '"':
                in_double = False
            i += 1
            continue
        if in_backtick:
            if c == "`":
                in_backtick = False
            i += 1
            continue
        if c == "'":
            in_single = True
        elif c == '"':
            in_double = True
        elif c == "`":
            in_backtick = True
        elif c == ";":
            return True
        elif c == "&" and i + 1 < n and s[i + 1] == "&":
            return True
        elif c == "|" and i + 1 < n and s[i + 1] == "|":
            return True
        i += 1
    return False


def card_rule_problems(card):
    """Rules for an action card a human can follow: one command or one click per step, no chains, no sudo
    inside a chain, an expect on every step, no placeholders, one-line done_when. Empty when fine."""
    out = []
    entry = card if isinstance(card, dict) else {}
    if entry.get("kind") != "action":
        return out
    steps = entry.get("steps") if isinstance(entry.get("steps"), list) else []
    if not steps:
        out.append("no steps")
    for i, st in enumerate(steps, 1):
        if not isinstance(st, dict):
            out.append("step %d is not an object" % i)
            continue
        text = st.get("text") if isinstance(st.get("text"), str) else ""
        command = st.get("command") if isinstance(st.get("command"), str) else ""
        for field, val in (("text", text), ("command", command)):
            if _chains(val):
                out.append("step %d chains commands: one command per step" % i)
                break
        for field, val in (("text", text), ("command", command)):
            if re.search(r"\bsudo\b", val, re.I):
                first = val.strip().split()[:1]
                if not first or first[0].lower() != "sudo" or _chains(val):
                    out.append("step %d: sudo must be a step of its own, first word" % i)
                    break
        if not _text(st.get("expect")):
            out.append("step %d has no expect" % i)
        for field, val in (("text", text), ("command", command)):
            mm = re.search(r"<[A-Za-z][^<>\n]*[A-Za-z0-9._-]>", val)
            if mm:
                out.append("step %d holds a placeholder %s" % (i, mm.group(0)))
                break
    dw = entry.get("done_when")
    if not isinstance(dw, str) or not dw.strip() or "\n" in dw:
        out.append('done_when must be one line asking for "pass" or the name of what failed')
    elif len(dw) > 120 or "pass" not in dw.lower():
        out.append('done_when must be one line asking for "pass" or the name of what failed')
    machine = entry.get("machine")
    if not isinstance(machine, str) or not machine.strip() or "\n" in machine:
        out.append("machine must name one machine")
    return out


def fixture_problems(fixtures):
    """Shape errors in a card's fixtures (a list, maybe empty, of {name, kind, target}); empty when fine. A `path`
    target starts `~/` and has no `..`; a `url` target is https."""
    if not isinstance(fixtures, list):
        return ["fixtures missing: list them, or write [] for none"]
    if len(fixtures) > FIXTURES_MAX:
        return ["more than %d fixtures" % FIXTURES_MAX]
    out = []
    names = [f.get("name") for f in fixtures if isinstance(f, dict)]
    for i, f in enumerate(fixtures, 1):
        if isinstance(f, dict) and isinstance(f.get("name"), str) and len(f["name"]) > FIXTURE_NAME_MAX:
            out.append("fixture %d: a name is at most %d characters" % (i, FIXTURE_NAME_MAX))
            continue
        if isinstance(f, dict) and names.count(f.get("name")) > 1:
            out.append("fixture %d: the name %r is used twice" % (i, f.get("name")))
            continue
        if not isinstance(f, dict) or not _text(f.get("name")) or f.get("kind") not in FIXTURE_KINDS \
                or not _text(f.get("target")):
            out.append("fixture %d needs name, kind (path or url) and target" % i)
            continue
        t = f["target"]
        if f["kind"] == "path" and (not t.startswith("~/") or ".." in t.split("/") or any(ch.isspace() for ch in t)):
            out.append("fixture %s: a path starts ~/ with no .." % f["name"])
        if f["kind"] == "url" and (not t.startswith("https://") or any(ch.isspace() for ch in t)):
            out.append("fixture %s: a url is https" % f["name"])
    return out


LOOK_FRESH_SECONDS = 15 * 60
LOOK_FUTURE_SECONDS = 60


def look_ready(entry, tz=None, now=None):
    """(True, "Ready: <build> installed, checked <local time>") for a look card that passed the three checks,
    else (False, reason). Not a look card: (True, "")."""
    if not is_look(entry):
        return True, ""
    req = requires_of(entry)
    nvr = package_nvr(req["package"])
    if nvr is None:
        return False, "the package name has no version"
    if not _text(entry.get("checked_by")):
        return False, "no step check"
    if entry.get("check_sha256") != req["sha256"]:
        return False, "the step check ran on another build"
    probs = step_problems(entry.get("steps")) + fixture_problems(entry.get("fixtures"))
    if probs:
        return False, probs[0]
    missing = [f["name"] for f in entry["fixtures"] if f.get("present") is not True]
    if missing:
        return False, "fixture not in place: " + ", ".join(missing)
    ready = entry.get("ready")
    if not isinstance(ready, dict) or not _text(ready.get("build")) or parse_time(ready.get("checked_at")) is None:
        return False, "not checked on the install machine"
    checked_at = parse_time(ready.get("checked_at"))
    now = now or datetime.datetime.now(datetime.timezone.utc)
    if (now - checked_at).total_seconds() > LOOK_FRESH_SECONDS:
        return False, "stale"
    if (checked_at - now).total_seconds() > LOOK_FUTURE_SECONDS:
        return False, "in the future"
    build = "%s %s" % nvr
    if ready["build"].strip() != build:
        return False, "installed is %s, the card needs %s" % (ready["build"].strip(), build)
    return True, "Ready: %s installed, checked %s" % (build, local_time(ready["checked_at"], tz))


def hold_looks(entries, tz=None, now=None):
    """(entries to show, number held): a look card that is not ready is never shown."""
    shown = [e for e in entries if look_ready(e, tz, now)[0]]
    return shown, len(entries) - len(shown)


def decision_key(entry):
    """What identifies a decision across refreshes: its project and item."""
    return (str(entry.get("project") or ""), str(entry.get("item") or ""))


def toggle_expanded(expanded, key):
    """The set of expanded decisions with key flipped (a new set; expanded is not changed)."""
    return expanded - {key} if key in expanded else expanded | {key}


def prune_expanded(expanded, entries):
    """The expanded decisions still in the feed; one that left the feed drops out."""
    return expanded & {decision_key(e) for e in entries}


def decisions_same(old, new):
    """Whether a refresh brought the same decisions (key order and spacing aside).

    Then the cards are not rebuilt: an open card keeps its box, its text, its cursor and
    its focus; only the "asked … ago" text moves on with the clock.
    """
    if old is None:
        return False
    return json.dumps(old, sort_keys=True) == json.dumps(new, sort_keys=True)


def answer_focus(focus, entries, answers):
    """The answer box to give the focus back to after the cards are rebuilt, or None.

    focus is (entry id, field, cursor offset) for the box that had the focus before the
    rebuild (field "text" or "note"), or None. It is kept while the entry is still in the
    feed and not answered (an answered card has no box any more).
    """
    if focus is None:
        return None
    aid = focus[0]
    if aid in answers or aid not in {str(e.get("id") or "") for e in entries if e.get("id")}:
        return None
    return focus


def decision_check_lines(entries, now=None, tz=None):
    """What the Decisions view would show, one ' | ' line per entry, the kind first, in the view's order; the Actions filter is ignored."""
    return [
        " | ".join((r["kind"], r["item"], r["project"], r["title"], "waiting for: " + r["waiting_for"],
                    "asked " + r["asked"] + (" (%s)" % r["asked_local"] if r["asked_local"] else ""))
                   + ((r["thread_url"],) if r["thread_url"] else ()))
        for r in decision_rows(entries, now, tz)
    ]


# ---- the Decisions view's Actions filter, saved on the viewer's machine -----


def decisions_filter_path(env=None):
    """$PO_DASHBOARD_DECISIONS_FILTER, else $XDG_CONFIG_HOME (default ~/.config)/po-dashboard/decisions.json."""
    env = os.environ if env is None else env
    path = (env.get(DECISIONS_FILTER_ENV) or "").strip()
    if path:
        return path
    base = (env.get("XDG_CONFIG_HOME") or "").strip()
    if not os.path.isabs(base):  # the XDG spec: a relative value is ignored
        base = os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(base, "po-dashboard", "decisions.json")


def _load_filter(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def load_actions_shown(path):
    """Whether Action entries show; on unless the file says {"actions": false} (missing or broken is on)."""
    data = _load_filter(path)
    if data is None:
        return True
    return not (data.get("actions") is False)


def load_decisions_shown(path):
    """Whether Choice entries show; on unless the file says {"decisions": false} (missing or broken is on)."""
    data = _load_filter(path)
    if data is None:
        return True
    return not (data.get("decisions") is False)


def _read_filter(path):
    data = _load_filter(path)
    return data if isinstance(data, dict) else {}


def _write_filter(path, key, shown):
    """Write one key, keeping the other. Raises DashboardError."""
    try:
        data = _read_filter(path)
        data[key] = bool(shown)
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=1)
            f.write("\n")
        os.replace(tmp, path)
    except OSError as e:
        raise DashboardError("cannot save the decisions filter: %s" % e)


def save_actions_shown(path, shown):
    """Write the actions filter atomically, keeping the decisions key. Raises DashboardError."""
    _write_filter(path, "actions", shown)


def save_decisions_shown(path, shown):
    """Write the decisions filter atomically, keeping the actions key. Raises DashboardError."""
    _write_filter(path, "decisions", shown)


def filter_decisions(entries, actions_shown, decisions_shown=True):
    """(entries to show, number of Action entries hidden, number of Choice entries hidden)."""
    actions_hidden = 0
    decisions_hidden = 0
    kept = []
    for e in entries:
        shape = decision_shape(e)
        if shape == "action" and not actions_shown:
            actions_hidden += 1
            continue
        if shape == "choice" and not decisions_shown:
            decisions_hidden += 1
            continue
        kept.append(e)
    return kept, actions_hidden, decisions_hidden


def decisions_status(shown, actions_hidden, decisions_hidden=0):
    """The status line: '3 waiting', with '· 1 action hidden' and '· 2 decisions hidden' parts when non-zero."""
    parts = ["%d waiting" % shown]
    if actions_hidden:
        parts.append("%d action hidden" % actions_hidden)
    if decisions_hidden:
        parts.append("%d decisions hidden" % decisions_hidden)
    return " \u00b7 ".join(parts)


# ---- the Team view's order, saved on the viewer's machine -------------------


def team_order_path(env=None):
    """$PO_DASHBOARD_TEAM_ORDER, else $XDG_CONFIG_HOME (default ~/.config)/po-dashboard/team-order.json."""
    env = os.environ if env is None else env
    path = (env.get(TEAM_ORDER_ENV) or "").strip()
    if path:
        return path
    base = (env.get("XDG_CONFIG_HOME") or "").strip()
    if not os.path.isabs(base):  # the XDG spec: a relative value is ignored
        base = os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(base, "po-dashboard", "team-order.json")


def load_team_order(path):
    """The saved agent names, in order; a missing, unreadable or malformed file is no order."""
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return []
    if isinstance(data, dict):
        data = data.get("order")
    if not isinstance(data, list):
        return []
    out = []
    for n in data:
        if isinstance(n, str) and n not in out:
            out.append(n)
    return out


def save_team_order(path, order):
    """Write the order atomically, creating the directory. Raises DashboardError."""
    try:
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"order": list(order)}, f, indent=1)
            f.write("\n")
        os.replace(tmp, path)
    except OSError as e:
        raise DashboardError("cannot save the team order: %s" % e)


def apply_team_order(entries, order):
    """The feed's entries in the saved order; agents not in it follow, in the feed's order."""
    rank = {n: i for i, n in enumerate(order)}
    last = len(rank)
    keyed = sorted(enumerate(entries), key=lambda p: (rank.get(str(p[1].get("agent") or "?"), last), p[0]))
    return [e for _, e in keyed]


def move_agent(shown, name, index):
    """The shown names with name moved to index (clamped); unchanged when name is not shown."""
    if name not in shown:
        return list(shown)
    out = [n for n in shown if n != name]
    out.insert(max(0, min(index, len(out))), name)
    return out


def merge_team_order(shown, order):
    """The order to save after a move: the shown names, then saved names not shown now (kept for later)."""
    return list(shown) + [n for n in order if n not in shown]


# ---- the new-event highlight -------------------------------------------------


def event_key(event):
    """The identity of an event across fetches: its whole content."""
    return json.dumps(event, sort_keys=True, separators=(",", ":"))


def page_events(events, shown):
    """The first `shown` of events (already sorted), the page the Events list holds with Show all on."""
    return list(events[:max(shown, 0)])


def with_archive(live, archive):
    """live and archive events as one list, newest first; an event in both (same event_key) counts once."""
    return sort_events(unique_events(list(live) + list(archive or [])))


def archive_only(live, archive):
    """The archived events that are not live, one copy each, newest first."""
    live_keys = {event_key(e) for e in live}
    return [e for e in sort_events(unique_events(archive or [])) if event_key(e) not in live_keys]


def report_plan(secs, archive_url, archive):
    """How the Reports range `secs` gets its events: 'live' (within the live window), 'merged' (live plus the
    archive, already fetched), 'fetch' (an archive url is set and nothing fetched yet) or 'unconfigured'."""
    if secs <= REPORT_LIVE_SECONDS:
        return "live"
    if archive is not None:
        return "merged"
    return "fetch" if archive_url else "unconfigured"


def report_reach(secs):
    """How far back Reports reads for range `secs` (v0.143): the range and the previous period of the same length,
    which its headline numbers and charts compare against."""
    return 2 * secs


def report_events(live, archive, secs):
    """The events the Reports aggregation reads for range `secs`: live, plus the archive when the range outruns the live window."""
    if secs <= REPORT_LIVE_SECONDS or archive is None:
        return live
    return with_archive(live, archive)


def shown_events(events, show_all, sort, shown, tz=None, archive=None):
    """(the events the list shows, the number held): the last LAST, or with Show all the first `shown` after the sort.

    Events with identical content share a key, so they show once. An archive (a list, or None) adds its
    events below the live ones, sorted on their own, whatever the sort; it counts only with Show all on.
    """
    if show_all:
        live = sorted_events(unique_events(sort_events(events)), sort, tz)
        held = live + sorted_events(archive_only(events, archive), sort, tz) if archive else live
        return page_events(held, shown), len(held)
    held = unique_events(visible(events, False))
    return sorted_events(held, sort, tz), len(held)


REPORTS_TITLE = "Reports"


def reports_status(range_index, as_of=None, now=None, tz=None):
    """The header's status line on Reports (v0.142), not the Events count: `7 d · as of 6:42 AM EST`, as_of being
    when the events last came in (`7 d · loading…` before the first fetch)."""
    label = REPORT_RANGES[range_index][0]
    return "%s \u00b7 %s" % (label, "as of " + clock_text(as_of, now, tz) if as_of else "loading\u2026")


def events_status(shown, held, show_all):
    """The Events status line: 'N of M events · all' with Show all on, 'M events · last 10' with it off."""
    if show_all:
        return "%d of %d events \u00b7 all" % (shown, held)
    return "%d events \u00b7 last %d" % (held, LAST)


def unique_events(events):
    """events without a second copy of any event_key, in order."""
    seen, out = set(), []
    for e in events:
        k = event_key(e)
        if k not in seen:
            seen.add(k)
            out.append(e)
    return out


def diff_cards(old_keys, new_keys):
    """(keys to add, keys to drop): in new_keys but not old_keys, and in old_keys but not new_keys."""
    old, new = set(old_keys), set(new_keys)
    return [k for k in new_keys if k not in old], [k for k in old_keys if k not in new]


class CardIndex:
    """The Events list's cards by event key, built only for a key not held yet. Gtk-free: the window passes make and drop."""

    def __init__(self):
        self.cards = {}
        self.keys = []
        self.built = 0  # card constructions so far

    def sync(self, keys, make, drop):
        add, gone = diff_cards(self.keys, keys)
        for k in gone:
            drop(self.cards.pop(k))
        for k in add:
            self.cards[k] = make(k)
            self.built += 1
        self.keys = list(keys)
        return add, gone


def new_keys(seen, events):
    """The keys of events not in seen (a set, or None before the first fetch, when nothing is new)."""
    keys = [event_key(e) for e in events]
    return [] if seen is None else [k for k in keys if k not in seen]


def prune_records(seen, born, events, now):
    """Prune the highlight records on every fetch.

    `seen` becomes the keys of the events just fetched (an event that leaves the
    feed leaves `seen`); `born` drops any key not in the feed or older than the
    fade window (FADE_SECONDS). `seen` may be None (before the first fetch) and
    is returned unchanged-safe; an event that stays keeps its `born`.
    Returns (seen, born).
    """
    keys = {event_key(e) for e in events}
    new_seen = keys
    new_born = {}
    for k, t in (born or {}).items():
        if k in keys and (now - t) <= FADE_SECONDS:
            new_born[k] = t
    return new_seen, new_born


def fade_step(elapsed, reduced=False):
    """Highlight steps left, FADE_STEPS (just appeared) down to 0 (normal), after elapsed seconds.

    With reduced motion the highlight stays at full strength and drops to 0 at FADE_SECONDS.
    """
    if elapsed >= FADE_SECONDS:
        return 0
    if reduced:
        return FADE_STEPS
    return max(0, min(FADE_STEPS, math.ceil(FADE_STEPS * (1 - max(elapsed, 0) / FADE_SECONDS))))


def mix(c1, c2, t):
    """'#rrggbb' t of the way from c1 to c2."""
    out = [round(int(c1[i:i + 2], 16) * (1 - t) + int(c2[i:i + 2], 16) * t) for i in (1, 3, 5)]
    return "#%02x%02x%02x" % tuple(out)


def fade_target(variant):
    return "#ffffff" if variant == "dark" else "#000000"


def card_color(variant, step):
    """The card colour with step highlight steps left: FADE_AMOUNT toward the target at FADE_STEPS, the base at 0."""
    return mix(PALETTES[variant]["base"], fade_target(variant), FADE_AMOUNT * step / FADE_STEPS)


def readable(fg, bg, variant, need=4.5):
    """fg, moved toward the variant's extreme in small steps until it reaches contrast need on bg."""
    for _ in range(40):
        if contrast_ratio(fg, bg) >= need:
            break
        fg = mix(fg, fade_target(variant), 0.1)
    return fg


FADE_TEXT = (("po-text", "text"), ("po-muted", "muted"), ("po-note", "muted"), ("po-warn", "warn"),
             ("po-pass", "pass"), ("po-fail", "fail"), ("po-skip", "skip"))


def fade_css(variant):
    """One rule set per highlight step: the card colour and text colours that stay AA on it."""
    pal, out = PALETTES[variant], []
    for n in range(1, FADE_STEPS + 1):
        bg = card_color(variant, n)
        out.append(".po-card.po-fade-%d { background-color: %s; }" % (n, bg))
        for cls, key in FADE_TEXT:
            out.append(".po-fade-%d .%s { color: %s; }" % (n, cls, readable(pal[key], bg, variant)))
    return "\n".join(out) + "\n"


# ---- the neumorphic style --------------------------------------------------
# One base colour per variant; surfaces are raised (outer light + dark shadow)
# or pressed (inset). Text and status colours are checked against the base by
# the tests, from the generated CSS itself.

PALETTES = {
    "light": {
        "base": "#e0e5ec", "light": "#ffffff", "dark": "#a3b1c6",
        "text": "#2b3440", "muted": "#4f5b6a",
        "pass": "#13693a", "fail": "#a8201a", "skip": "#5a5f66", "warn": "#7a4f00",
        "accent": "#1f5fa8",
        # v0.143: the report charts. Projects: five colour-blind-safe hues (blue, orange, purple, teal, olive) whose
        # lightness differs by CHART_LIGHTNESS_STEP or more, so they read in greyscale; failed legs: the fail hue in
        # lightness steps, most failures darkest. Every one reaches 3:1 on the base.
        "series": ["#023b76", "#c16d10", "#40015e", "#0e7869", "#61510b"], "legs": ["#770a0a", "#9e362d", "#c75b50"],
        # v0.142: a control's edge (3:1 on base), the text on a checked control's accent fill, the hairline between
        # flat rows, and a panel's rim (dark mode: a lighter top edge, since its shadows are 1.2:1)
        "edge": "#6f7a8a", "on_accent": "#ffffff", "hairline": "#b8c2ce", "rim": "#e0e5ec", "rim_top": "#ffffff",
    },
    "dark": {
        "base": "#2b2f36", "light": "#383d46", "dark": "#1e2126",
        "text": "#e8ebf0", "muted": "#aab2bf",
        "pass": "#6fdc9a", "fail": "#ff9a94", "skip": "#aab2bf", "warn": "#f0c75e",
        "accent": "#7fb2ff",
        "series": ["#88bcfe", "#c56e04", "#fff1bb", "#c086e8", "#67ead3"], "legs": ["#fed3cd", "#fe988a", "#d96b5f"],
        "edge": "#7b8494", "on_accent": "#0b1a2b", "hairline": "#454b55", "rim": "#454b55", "rim_top": "#565e6a",
    },
}

CSS_TEMPLATE = """\
window.po-dashboard { background-color: %(base)s; color: %(text)s; }
.po-header { background-color: %(base)s; border-radius: 18px; padding: 12px 18px; margin: 18px 18px 6px 18px;
  border: 1px solid %(rim)s; border-top-color: %(rim_top)s;
  box-shadow: 6px 6px 12px %(dark)s, -6px -6px 12px %(light)s; }
.po-title { color: %(text)s; font-weight: 700; font-size: 16px; }
.po-status { color: %(muted)s; font-size: 12px; }
.po-error { color: %(fail)s; font-weight: 600; }
.po-toggle { background-color: %(base)s; background-image: none; color: %(text)s; border: 1px solid %(edge)s; border-radius: 14px;
  padding: 8px 16px; box-shadow: 4px 4px 8px %(dark)s, -4px -4px 8px %(light)s; }
.po-toggle:checked { background-color: %(accent)s; color: %(on_accent)s; border-color: %(accent)s; font-weight: 700; box-shadow: none; }
.po-toggle:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-list { background-color: transparent; padding: 6px 18px 18px 18px; }
.po-card { background-color: %(base)s; border-radius: 14px; padding: 12px 16px; margin: 8px 0;
  border: 1px solid %(rim)s; border-top-color: %(rim_top)s;
  box-shadow: 5px 5px 10px %(dark)s, -5px -5px 10px %(light)s; }
.po-panel { background-color: %(base)s; border-radius: 18px; padding: 4px 0; margin: 6px 18px 18px 18px;
  border: 1px solid %(rim)s; border-top-color: %(rim_top)s;
  box-shadow: 5px 5px 10px %(dark)s, -5px -5px 10px %(light)s; }
.po-list.po-panel { padding: 4px 0; }
.po-panel.po-flush { margin: 6px 0 18px 0; }
.po-panel .po-row { box-shadow: none; border: none; border-radius: 0; margin: 0 12px; padding: 10px 3px;
  border-top: 1px solid %(hairline)s; }
.po-panel .po-row:first-child { border-top-color: transparent; }
.po-text { color: %(text)s; }
.po-muted { color: %(muted)s; font-size: 12px; }
.po-warn { color: %(warn)s; font-size: 12px; font-weight: 700; }
.po-note { color: %(muted)s; }
.po-note:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-pass { color: %(pass)s; font-weight: 700; }
.po-fail { color: %(fail)s; font-weight: 700; }
.po-skip { color: %(skip)s; font-weight: 700; }
.po-live { color: %(pass)s; font-weight: 700; }
.po-free { color: %(pass)s; font-weight: 700; border-radius: 10px; padding: 2px 10px;
  box-shadow: inset 3px 3px 6px %(dark)s, inset -3px -3px 6px %(light)s; }
.po-kind { font-size: 12px; font-weight: 700; }
.po-kind-choice { color: %(accent)s; }
.po-kind-action { color: %(warn)s; }
.po-kind-unformatted { color: %(fail)s; }
.po-answered { color: %(accent)s; font-weight: 700; }
.po-link link { color: %(accent)s; font-weight: 700; }
.po-already { color: %(warn)s; font-weight: 700; }
.po-light-active { color: %(pass)s; }
.po-light-idle { color: %(warn)s; }
.po-light-inactive { color: %(fail)s; }
.po-errored .po-text, .po-errored .po-light-active, .po-errored .po-light-idle, .po-errored .po-light-inactive { color: %(muted)s; }
.po-pcard:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-card switch { border: 1px solid %(muted)s; }
.po-card switch:checked { border-color: %(accent)s; }
.po-badge { color: %(muted)s; border: 1px solid %(muted)s; border-radius: 6px; padding: 0 6px; font-size: 12px; }
.po-off-badge { color: %(muted)s; border: 1px solid %(muted)s; border-radius: 6px; padding: 0 8px; font-size: 12px; font-weight: 700; }
.po-off .po-text { color: %(muted)s; }
.po-team switch { border: 1px solid %(muted)s; }
.po-team switch:checked { border-color: %(accent)s; }
.po-view { background-color: %(base)s; background-image: none; color: %(text)s; border: 1px solid %(edge)s; border-radius: 14px;
  padding: 8px 16px; box-shadow: 4px 4px 8px %(dark)s, -4px -4px 8px %(light)s; }
.po-view:checked { background-color: %(accent)s; color: %(on_accent)s; border-color: %(accent)s; font-weight: 700; box-shadow: none; }
.po-view:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-dhead { background-color: %(base)s; background-image: none; color: %(text)s; border: none; border-radius: 10px;
  box-shadow: none; padding: 0; min-height: 0; }
.po-dhead:hover { background-color: %(base)s; }
.po-dhead:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-subrow { margin: 0 18px 0 18px; }
/* GTK sizes min-height on the content box: 18 + 2 x 2 padding + 2 x 1 border = a 24 px button (ui-guidelines 1.10) */
.po-small { background-color: %(base)s; background-image: none; color: %(text)s; border: 1px solid %(edge)s; border-radius: 10px;
  padding: 2px 12px; min-height: 18px; font-size: 12px; box-shadow: 3px 3px 6px %(dark)s, -3px -3px 6px %(light)s; }
.po-small:checked { background-color: %(accent)s; color: %(on_accent)s; border-color: %(accent)s; font-weight: 700; box-shadow: none; }
.po-small:disabled { color: %(muted)s; border-color: %(hairline)s; box-shadow: none; }
.po-small:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-chart { background-color: %(base)s; border-radius: 14px; padding: 24px 16px; margin: 8px 0;
  border: 1px solid %(rim)s; border-top-color: %(rim_top)s; box-shadow: inset 4px 4px 8px %(dark)s, inset -4px -4px 8px %(light)s; }
.po-chart-draw:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-chart-title { color: %(text)s; font-weight: 700; font-size: 14px; }
.po-tile { background-color: %(base)s; border-radius: 14px; padding: 10px 14px; border: 1px solid %(rim)s; border-top-color: %(rim_top)s;
  box-shadow: 4px 4px 8px %(dark)s, -4px -4px 8px %(light)s; margin: 4px; }
.po-tile-value { color: %(text)s; font-weight: 700; font-size: 24px; }
.po-colhead { background-color: transparent; background-image: none; border: none; box-shadow: none; padding: 2px 0; min-height: 0; }
.po-colhead:hover { background-color: transparent; }
.po-colhead:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-team:focus-visible { outline: 2px solid %(text)s; outline-offset: 2px; }
.po-team.po-drop { box-shadow: inset 4px 4px 8px %(dark)s, inset -4px -4px 8px %(light)s; }
"""

# (foreground selector, background selector, role): each pair must reach 4.5:1.
CONTRAST_PAIRS = [
    (".po-text", ".po-card", "card text"),
    (".po-muted", ".po-card", "card detail text"),
    (".po-note", ".po-card", "note icon"),
    (".po-warn", ".po-card", "slow run time"),
    (".po-pass", ".po-card", "pass status"),
    (".po-fail", ".po-card", "fail status"),
    (".po-skip", ".po-card", "skip status"),
    (".po-live", ".po-card", "working dot"),
    (".po-free", ".po-card", "free badge"),
    (".po-light-active", ".po-card", "active light"),
    (".po-light-idle", ".po-card", "idle light"),
    (".po-light-inactive", ".po-card", "inactive light"),
    (".po-kind-choice", ".po-card", "choice badge"),
    (".po-kind-action", ".po-card", "action badge"),
    (".po-kind-unformatted", ".po-card", "unformatted badge"),
    (".po-answered", ".po-card", "answered/sent status"),
    (".po-link link", ".po-card", "thread link"),
    (".po-already", ".po-card", "already answered status"),
    (".po-badge", ".po-card", "inactive badge"),
    (".po-off-badge", ".po-card", "OFF badge of a switched-off agent"),
    (".po-off .po-text", ".po-card", "muted text of a switched-off agent's line"),
    (".po-view", ".po-view", "view toggle label"),
    (".po-view:checked", ".po-view:checked", "selected view label on its accent fill"),
    (".po-small", ".po-small", "small button label"),
    (".po-small:checked", ".po-small:checked", "selected small button label on its accent fill"),
    (".po-small:disabled", ".po-small", "disabled small button label"),
    (".po-toggle:checked", ".po-toggle:checked", "selected toggle label on its accent fill"),
    (".po-dhead", ".po-dhead", "collapsed decision header"),
    (".po-text", ".po-dhead", "decision header text"),
    (".po-muted", ".po-dhead", "decision header detail text"),
    (".po-kind-choice", ".po-dhead", "decision header choice badge"),
    (".po-kind-action", ".po-dhead", "decision header action badge"),
    (".po-kind-unformatted", ".po-dhead", "decision header unformatted badge"),
    (".po-title", ".po-header", "header title"),
    (".po-status", ".po-header", "header status line"),
    (".po-toggle", ".po-toggle", "toggle label"),
    (".po-error", ".po-header", "error line"),
    ("window.po-dashboard", "window.po-dashboard", "window text"),
]


# v0.142 (P1.10, P2.7): (selector, property, role): every control's edge and a selected control's accent fill reach 3:1
# against the surface (the window's base), so a control and its selected state show without their shadows.
EDGE_PAIRS = [
    (".po-view", "border", "view tab edge"),
    (".po-small", "border", "small button edge"),
    (".po-toggle", "border", "toggle edge"),
    (".po-view:checked", "background-color", "selected view tab fill"),
    (".po-small:checked", "background-color", "selected small button fill (range, Show all, Reports, Archive, Actions)"),
    (".po-toggle:checked", "background-color", "selected toggle fill"),
]


def css_color(value):
    """The #rrggbb colour in a CSS value (`1px solid #6f7a8a` gives #6f7a8a), or None."""
    m = re.search(r"#[0-9a-fA-F]{6}\b", value or "")
    return m.group(0).lower() if m else None


def css(variant):
    return CSS_TEMPLATE % PALETTES[variant] + fade_css(variant)


def css_properties(text):
    """{selector: {property: value}} for the plain rules of a CSS text (no nesting, no at-rules)."""
    out = {}
    for sel, body in re.findall(r"([^{}]+)\{([^{}]*)\}", re.sub(r"/\*.*?\*/", "", text, flags=re.S)):
        for s in sel.split(","):
            props = out.setdefault(s.strip(), {})
            for decl in body.split(";"):
                if ":" in decl:
                    k, v = decl.split(":", 1)
                    props[k.strip()] = v.strip()
    return out


CHART_LIGHTNESS_STEP = 9  # v0.143: the least CIE L* difference between two series colours of one palette


def lightness(hexcolor):
    """CIE L* (0 black to 100 white) of a colour: what is left of it in greyscale."""
    y = luminance(hexcolor)
    return 116 * y ** (1 / 3) - 16 if y > 216 / 24389 else y * 24389 / 27


def chart_colour(variant, key):
    """The hex colour of a chart shape's colour key in `variant`: a palette name ("pass", "muted", ...), a
    ("series", n) or ("legs", n) entry, or ("ink", key): black or white text, whichever reads better on `key`."""
    pal = PALETTES[variant]
    if isinstance(key, tuple) and key[0] == "ink":
        bg = chart_colour(variant, key[1])
        return max(("#000000", "#ffffff"), key=lambda ink: contrast_ratio(ink, bg))
    return pal[key[0]][key[1]] if isinstance(key, tuple) else pal[key]


def luminance(hexcolor):
    chans = [int(hexcolor[i:i + 2], 16) / 255 for i in (1, 3, 5)]
    lin = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in chans]
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]


def contrast_ratio(a, b):
    hi, lo = sorted((luminance(a), luminance(b)), reverse=True)
    return (hi + 0.05) / (lo + 0.05)


PROJECT_FILTERS = (("All", "all"), ("TODO", "todo"), ("DOING", "doing"), ("DONE", "done"), ("RELEASED", "released"))
RELEASED_SETUP_OPEN = "released, setup %d open"  # the muted note of a released item whose setup steps are open (v0.84)


def project_view_state(open_project=None, filters=None):
    """The Projects view state: which project is open (None = the overview) and each project's filter."""
    return {"open": open_project, "filters": dict(filters or {})}


def project_state_open(state, name):
    """Open a project's screen; its filter is kept per project while the window is open."""
    return dict(state, open=name)


def project_state_back(state):
    return dict(state, open=None)


PROJECT_DEFAULT_FILTER = "doing"  # v0.142: a project screen opens on DOING (newest first), not on All oldest first


def project_state_filter(state, name):
    key = str(state["filters"].get(name, PROJECT_DEFAULT_FILTER)).strip().lower()
    return key if key in dict((k, k) for _l, k in PROJECT_FILTERS) else PROJECT_DEFAULT_FILTER


def project_state_set_filter(state, name, key):
    return dict(state, filters=dict(state["filters"], **{name: str(key).strip().lower()}))


def project_state_reconcile(state, projects):
    """A refresh: the open project that left the feed returns to the overview; filters of departed projects drop."""
    names = {pr["project"] for pr in projects or []}
    return {"open": state["open"] if state["open"] in names else None,
            "filters": {k: v for k, v in state["filters"].items() if k in names}}


def project_screen(pr, key="all", now=None):
    """What a project screen shows: header (name, light and its word), the filter buttons with their counts, and one
    row per item, newest first (the feed's order reversed: a backlog lists its oldest item first). Agents are as the
    feed gives them; none = a muted dash (agents empty, dash true). empty is what an empty filter says. stamp_lines
    (v0.248) is an open item's muted lines under its title: a stamp running, then its last stamp; [] for the rest."""
    items = pr.get("items") or []
    counts = project_counts(items)
    light = project_light(pr.get("last_event"), now)
    filters = [{"label": lab, "key": k, "count": len(items) if k == "all" else counts[k]} for lab, k in PROJECT_FILTERS]
    rows = []
    for it in reversed(filter_items(items, key)):
        full = str(it.get("status") or "").strip()
        status = item_word(it)
        note = full[len(full.split()[0]):].strip() if full else ""
        setup = setup_badge(it)
        if status == "DONE" and it.get("released") is True:
            # The count joins the released note, so the row says it once: `released, setup 2 open`.
            rel = RELEASED_SETUP_OPEN % setup_open(it)
            note = ("%s, %s" % (note, rel)) if note else rel
            setup = None
        agents = list(it.get("agents") or [])
        idle = idle_label(it) if status in _PROJECT_STATUSES_DOING else None
        rows.append({"idle": idle[0] if idle else "", "stalled": bool(idle and idle[1]),
                     "idle_words": (idle[0] + (", stalled" if idle[1] else "")) if idle else "",  # never colour alone
                     "item": it.get("item", ""), "title": it.get("title", ""), "status": status, "note": note,
                     "full": full, "agents": agents, "setup": setup,
                     "live": status == "DOING" and bool(agents),
                     "stamp_lines": stamp_lines(it) if status in _PROJECT_STATUSES_DOING else [],
                     "dash": not agents})
    name = str(pr.get("project", ""))
    release = release_label(pr)
    label = dict((k, lab) for lab, k in PROJECT_FILTERS).get(str(key).strip().lower(), "All")
    word = project_light_word(pr.get("last_event"), now, pr.get("active") if isinstance(pr.get("active"), bool) else None)
    return {"name": name, "light": light, "word": word, "text": "%s, %s, %s" % (name, word, release["text"]), "filters": filters,
            "rows": rows, "lost": not_in_filter_line(items), "release": release,
            "empty": "no %s items" % label if items and label != "All" else "no items"}
