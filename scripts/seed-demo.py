#!/usr/bin/env python3
"""Fill a demo Work Tracker with made-up data through its assistant tools (the way an
assistant would), so the app's own rules apply. scripts/demo.sh runs it.

    scripts/seed-demo.py .build/demo/WorkTracker.app

It talks through that app's own `worktracker mcp`, which reads the app's port and key
and only sends them to a running Work Tracker of the same bundle ID. The script refuses
the installed app's bundle ID, so it can never touch the real data.
"""
import datetime as dt
import json
import os
import plistlib
import random
import subprocess
import sys

if len(sys.argv) != 2:
    sys.exit("usage: scripts/seed-demo.py PATH/TO/WorkTracker.app (scripts/demo.sh runs it)")
APP = sys.argv[1].rstrip("/")
with open(f"{APP}/Contents/Info.plist", "rb") as info:
    BUNDLE_ID = plistlib.load(info)["CFBundleIdentifier"]
DEMO_ID = "com.worktracker.app.demo"
DEMO_DATA = os.path.expanduser(f"~/Library/Application Support/WorkTracker ({DEMO_ID})") + "/"
if BUNDLE_ID != DEMO_ID:
    sys.exit(f"seed-demo: {APP} is {BUNDLE_ID}; only the demo build ({DEMO_ID}) gets made-up data")

bridge = subprocess.Popen([f"{APP}/Contents/Helpers/worktracker", "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, env={k: v for k, v in os.environ.items() if k != "WORKTRACKER_BUNDLE_ID"})
calls = 0


def send(method, params):
    global calls
    calls += 1
    bridge.stdin.write(json.dumps({"jsonrpc": "2.0", "id": calls, "method": method, "params": params}) + "\n")
    bridge.stdin.flush()
    line = bridge.stdout.readline()
    if not line:
        sys.exit("seed-demo: the demo's worktracker mcp stopped")
    response = json.loads(line)
    if "error" in response:
        sys.exit(f"seed-demo: {response['error']['message']}")
    return response["result"]


def tool(name, /, **arguments):
    """Call one tool; stop on the first error, which the app explains."""
    result = send("tools/call", {"name": name, "arguments": arguments})
    text = result["content"][0]["text"]
    if result.get("isError"):
        sys.exit(f"seed-demo: {name} failed: {text}")
    return json.loads(text) if text.startswith(("{", "[")) else text


# The bridge already refused anything but a running Work Tracker of this bundle ID. The app
# itself also says which build it is, which database it opened (not, say, the real one
# chosen in Settings ▸ Storage) and that it doesn't sync, before anything is written.
info = send("initialize", {"protocolVersion": "2025-06-18"})
identity = info.get("_meta", {}).get("worktracker", {})
if info["serverInfo"]["name"] != "work-tracker" or identity.get("bundle_id") != DEMO_ID:
    sys.exit(f"seed-demo: the server isn't the demo ({identity.get('bundle_id')})")
if not os.path.realpath(identity.get("store_path", "")).startswith(os.path.realpath(DEMO_DATA) + os.sep):
    sys.exit(f"seed-demo: the demo uses the database {identity.get('store_path')}, not one in {DEMO_DATA}; nothing written")
if identity.get("sync_enabled") is not False:
    sys.exit("seed-demo: the demo syncs with other Macs; turn sync off in it first; nothing written")

rng = random.Random(2026)
overview = tool("get_overview")
now = dt.datetime.strptime(overview["now"], "%Y-%m-%d %H:%M")
today = now.date()
year = today.year
start = dt.date(year, 1, 1)
schedule_change = dt.date(year, 9, 1)  # 90% from September: Fridays are half days


def day(date):
    return date.isoformat()


def days(first, last):
    while first <= last:
        yield first
        first += dt.timedelta(days=1)


def scheduled_hours(date):
    if date.weekday() >= 5:
        return 0
    if date >= schedule_change and date.weekday() == 4:
        return 4.2
    return 8.4


# Settings and schedule
tool("update_settings", tracking_start=day(start), opening_balance_hours=12.5, vacation_entitlement_days=25,
     carry_over_vacation=True, opening_vacation_carry_over_days=3, full_time_weekly_hours=42)
tool("set_schedule", effective_from="initial", hours=[8.4, 8.4, 8.4, 8.4, 8.4, 0, 0])
tool("set_schedule", effective_from=day(schedule_change), hours=[8.4, 8.4, 8.4, 8.4, 4.2, 0, 0])

# Projects and a custom absence category
for name, color in [("Client Portal", "blue"), ("Data Migration", "orange"), ("Internal", "teal"),
                    ("Reporting", "purple"), ("Legacy CRM", "red")]:
    tool("create_project", name=name, color=color)
tool("create_absence_category", name="Further training", rule="reduce_hours", color="indigo", icon="graduationcap.fill")

# Absences: done and planned
holidays = {}
for y in (year, year + 1):
    for holiday in tool("list_holidays", year=y)["holidays"]:
        holidays[holiday["date"]] = holiday["half_day"]


def monday(month, nth):
    first = dt.date(year, month, 1)
    return first + dt.timedelta(days=(7 - first.weekday()) % 7 + 7 * (nth - 1))


absences = {}  # date → half day?
for first, last, category, half in [
    (monday(2, 2), monday(2, 2) + dt.timedelta(days=4), "vacation", False),
    (monday(3, 3) + dt.timedelta(days=1), monday(3, 3) + dt.timedelta(days=2), "sick", False),
    (monday(5, 2) + dt.timedelta(days=2), monday(5, 2) + dt.timedelta(days=3), "Further training", False),
    (monday(7, 3), monday(7, 3) + dt.timedelta(days=8), "vacation", False),
    (monday(9, 4) + dt.timedelta(days=4), monday(9, 4) + dt.timedelta(days=4), "sick", True),
    (monday(10, 2), monday(10, 2) + dt.timedelta(days=4), "vacation", False),
    (dt.date(year, 12, 21), dt.date(year + 1, 1, 2), "vacation", False),
]:
    result = tool("set_absences", **{"from": day(first), "to": day(last), "category": category, "half_day": half})
    for date in result["days"]:
        absences[date] = half

# Time entries, every working day up to yesterday, except a few forgotten ones
forgotten = {day(d) for d in (today - dt.timedelta(days=n) for n in (5, 12, 26)) if d.weekday() < 5}
notes = ["", "", "", "Code review", "Planning", "Customer call", "Bug fixing", "Documentation", "Workshop prep"]
entries = []


def project_for(date, afternoon):
    if date < dt.date(year, 4, 1):
        return rng.choice(["Client Portal", "Client Portal", "Legacy CRM", "Reporting"])
    if date < dt.date(year, 9, 1):
        return rng.choice(["Client Portal", "Data Migration", "Data Migration", "Reporting"])
    return rng.choice(["Data Migration", "Data Migration", "Client Portal", "Reporting"] if afternoon else
                      ["Data Migration", "Client Portal", "Reporting"])


def clock(minutes):
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


for date in days(start, today - dt.timedelta(days=1)):
    key = day(date)
    expected = scheduled_hours(date)
    if expected == 0 or key in forgotten or (key in holidays and not holidays[key]) or (key in absences and not absences[key]):
        continue
    if key in holidays or key in absences:
        expected /= 2
    target = round((expected + rng.choice([-0.5, -0.25, 0, 0, 0.25, 0.5, 0.75])) * 4) / 4
    begin = rng.choice([450, 465, 480, 480, 495, 510])  # 07:30 … 08:30
    if date.weekday() == 0:
        entries.append({"date": key, "start": clock(begin), "end": clock(begin + 30), "project": "Internal", "note": "Team meeting"})
        begin += 30
        target -= 0.5
    if target <= 4.5:
        entries.append({"date": key, "start": clock(begin), "end": clock(begin + int(target * 60)),
                        "project": project_for(date, False), "note": rng.choice(notes)})
        continue
    morning = rng.choice([180, 195, 210, 225])
    entries.append({"date": key, "start": clock(begin), "end": clock(begin + morning),
                    "project": project_for(date, False), "note": rng.choice(notes)})
    after_lunch = begin + morning + rng.choice([30, 45, 60])
    entries.append({"date": key, "start": clock(after_lunch), "end": clock(after_lunch + int(target * 60) - morning),
                    "project": project_for(date, True), "note": rng.choice(notes)})

for batch in range(0, len(entries), 200):
    tool("add_entries", entries=entries[batch:batch + 200])
tool("update_project", project="Legacy CRM", archived=True)

# Today: the morning, and the timer since lunch
if now.hour >= 13:
    tool("add_entries", entries=[{"date": day(today), "start": "08:15", "end": "12:00", "project": "Data Migration"}])
    tool("start_timer", project="Data Migration", at="13:00")
elif now.hour >= 9:
    tool("start_timer", project="Data Migration", at="08:15")

# Calls over the last ten weeks
callers = [("Meier", "Credit", ["Mortgage", "Credit limit"]), ("Keller", "Operations", ["Payment stuck", "Login problem"]),
           ("Huber", "Private Banking", ["Portfolio report", "Login problem"]), ("Brunner", "Credit", ["Mortgage"]),
           ("Schmid", "Operations", ["Card blocked", "Payment stuck"]), ("Weber", "", ["Statement copy"])]
logged = 0
for date in days(today - dt.timedelta(days=70), today):
    if date.weekday() >= 5 or day(date) in absences or (day(date) in holidays and not holidays[day(date)]):
        continue
    for _ in range(rng.choice([0, 1, 1, 2, 3])):
        minutes = rng.randint(8 * 60, 17 * 60)
        if date == today and minutes >= now.hour * 60 + now.minute:
            continue
        caller, department, topics = rng.choice(callers)
        tool("log_call", caller=caller, topic=rng.choice(topics), department=department,
             length=rng.choice(["short", "short", "short", "medium", "medium", "long"]),
             solved_by_me=rng.random() < 0.7, at=f"{day(date)} {clock(minutes)}")
        logged += 1

bridge.stdin.close()
bridge.wait()
print(f"seed-demo: {len(entries)} entries, {len(absences)} absence days, {logged} calls ({calls} tool calls)")
