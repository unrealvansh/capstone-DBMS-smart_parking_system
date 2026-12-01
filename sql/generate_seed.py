"""Generates 02_seed_data.sql (deterministic). Times are written as NOW() +/- INTERVAL so
the demo data is always "recent" whenever the script is loaded.
Run:  python sql/generate_seed.py   (writes sql/02_seed_data.sql)"""
import hashlib, math, random, pathlib

random.seed(42)
PW = hashlib.sha256(b"pass123").hexdigest()       # every demo account uses pass123
out = []
def ins(table, cols, rows):
    out.append(f"INSERT INTO {table} ({', '.join(cols)}) VALUES\n" +
               ",\n".join("(" + ", ".join(rows_v) + ")" for rows_v in rows) + ";\n")
def q(s): return "'" + str(s).replace("'", "''") + "'"
def t(minutes_ago):                                 # minutes relative to load time
    return f"NOW() - INTERVAL {minutes_ago} MINUTE" if minutes_ago >= 0 else f"NOW() + INTERVAL {-minutes_ago} MINUTE"

first = "Aarav Vivaan Aditya Ananya Diya Isha Kabir Rohan Sneha Priya Arjun Neha Karan Pooja Rahul Simran Varun Meera Yash Tanvi Nikhil Riya Siddharth Kavya Manav Aisha Dev Nisha Om Sakshi Harsh Anjali Parth Zoya Rudra Ira".split()
last = "Sharma Verma Patel Gupta Singh Iyer Nair Rao Mehta Joshi Kulkarni Deshmukh".split()

# ---------- users: 1 admin, 3 security, 36 regular ----------
users = [(1, "Admin Officer", "admin@park.edu", "9000000001", "Admin")]
for i in range(1, 4):
    users.append((1 + i, f"Guard {i}", f"guard{i}@park.edu", f"900000001{i}", "Security"))
for i, fn in enumerate(first):
    uid = 5 + i
    users.append((uid, f"{fn} {random.choice(last)}", f"{fn.lower()}{uid}@park.edu",
                  f"98{random.randint(10000000, 99999999)}", random.choice(["Student"] * 3 + ["Employee", "Resident"])))
ins("users", ["user_id", "full_name", "email", "phone", "user_type", "password_hash"],
    [[str(u[0]), q(u[1]), q(u[2]), q(u[3]), q(u[4]), q(PW)] for u in users])
regular = [u[0] for u in users if u[4] in ("Student", "Employee", "Resident")]
guards = [2, 3, 4]

# ---------- vehicles ----------
vehicles, vid = [], 1
models = {"Car": ["Swift", "i20", "Nexon", "City", "Creta"], "Bike": ["Splendor", "Activa", "Pulsar", "Classic 350"], "EV": ["Nexon EV", "MG ZS EV", "Ather 450"]}
for uid in regular:
    for _ in range(random.choice([1, 1, 2])):
        vt = random.choice(["Car"] * 4 + ["Bike"] * 4 + ["EV"])
        reg = f"MH{random.randint(1, 50):02d}{random.choice('ABCDEFGHJK')}{random.choice('ABCDEFGHJK')}{random.randint(1000, 9999)}"
        vehicles.append((vid, reg, uid, vt, random.choice(models[vt]))); vid += 1
ins("vehicles", ["vehicle_id", "reg_no", "owner_id", "vehicle_type", "model"],
    [[str(v[0]), q(v[1]), str(v[2]), q(v[3]), q(v[4])] for v in vehicles])

# ---------- zones & slots ----------
zones = [(1, "Zone A - Main Gate", "Near main entrance", 30), (2, "Zone B - Library", "Behind central library", 25),
         (3, "Zone C - Hostel", "Boys/Girls hostel road", 10), (4, "Zone D - Admin Block", "Admin building basement", 40)]
ins("parking_zones", ["zone_id", "zone_name", "location", "hourly_rate"],
    [[str(z[0]), q(z[1]), q(z[2]), str(z[3])] for z in zones])
rate = {z[0]: z[3] for z in zones}
layout = {1: [("Car", 15)], 2: [("Car", 10), ("EV", 5)], 3: [("Bike", 20)], 4: [("Car", 8), ("EV", 2)]}
slots, sid = [], 1
for zid, parts in layout.items():
    n = 1
    for stype, cnt in parts:
        for _ in range(cnt):
            slots.append([sid, zid, f"{'ABCD'[zid-1]}-{n:02d}", stype, "Available"]); sid += 1; n += 1
slots[-1][4] = "Maintenance"                         # one slot under repair
usable = {s[0]: s for s in slots if s[4] != "Maintenance"}
# History is anchored to midnight so hour-of-day is realistic (peak-hour reports):
# an instant = (days_ago, minute_of_day) -> absolute minute  -days_ago*1440 + minute
def d(abs_min):
    days, mins = divmod(abs_min, 1440)               # days is negative for the past
    return f"CURDATE() - INTERVAL {-days} DAY + INTERVAL {mins} MINUTE"
busy = {s: [] for s in usable}                      # slot_id -> [(start, end)] absolute minutes
def free(slot, a, b):                               # 15-min turnover gap
    return all(not (a < y + 15 and b + 15 > x) for x, y in busy[slot])
def slot_for(vtype, a, b):
    c = [s for s, row in usable.items() if row[3] == vtype and free(s, a, b)]
    return random.choice(c) if c else None
HOURS = list(range(7, 19))
WEIGHT = [3, 8, 10, 9, 6, 5, 6, 5, 4, 6, 7, 3]       # morning + evening peaks

reservations, entries, exits = [], [], []
def visit(v, start, dur, with_res, status="Completed"):
    end = start + dur
    s = slot_for(v[3], start, end)
    if s is None: return False
    busy[s].append((start, end))
    rid = None
    if with_res:
        rid = len(reservations) + 1
        reservations.append([rid, v[2], v[0], s, d(start), d(end), status, d(start - random.randint(60, 2880))])
    if status == "Completed":
        e_in = start + random.randint(0, 15)
        e_out = end + random.randint(-20, 10)
        eid = len(entries) + 1
        entries.append([eid, v[0], s, rid, d(e_in), random.choice(guards)])
        hours = max(1, math.ceil((e_out - e_in) / 60))
        exits.append([len(exits) + 1, eid, d(e_out), hours * rate[usable[s][1]]])
    return True

def hist_start():                                   # some day in the last 30, weighted hour
    return -random.randint(1, 30) * 1440 + random.choices(HOURS, WEIGHT)[0] * 60 + random.choice([0, 15, 30, 45])
# history: reservations (completed / no-show / cancelled) + walk-ins
for _ in range(650):
    visit(random.choice(vehicles), hist_start(), random.choice([60, 120, 120, 180, 240, 300]), True,
          random.choices(["Completed", "NoShow", "Cancelled"], [82, 10, 8])[0])
for _ in range(300):
    visit(random.choice(vehicles), hist_start(), random.choice([60, 90, 120, 180, 240]), False)

# vehicles parked right now (open entry, no exit) -> slot Occupied
inside = set()
for v in random.sample(vehicles, 9):
    s = random.choice([x for x, row in usable.items() if row[3] == v[3] and row[4] == "Available"])
    entries.append([len(entries) + 1, v[0], s, None, t(random.randint(20, 180)), random.choice(guards)])
    usable[s][4] = "Occupied"; inside.add(s)

# upcoming active reservations: tomorrow / day after, never on a slot that is occupied now
for _ in range(12):
    v = random.choice(vehicles)
    start = random.randint(1, 2) * 1440 + random.choice(HOURS) * 60
    end = start + random.choice([60, 120, 180])
    c = [x for x, row in usable.items() if row[3] == v[3] and x not in inside and free(x, start, end)]
    if not c: continue
    s = random.choice(c); busy[s].append((start, end))
    reservations.append([len(reservations) + 1, v[2], v[0], s, d(start), d(end), "Active", t(random.randint(10, 600))])

ins("parking_slots", ["slot_id", "zone_id", "slot_code", "slot_type", "status"],
    [[str(s[0]), str(s[1]), q(s[2]), q(s[3]), q(s[4])] for s in slots])
ins("reservations", ["res_id", "user_id", "vehicle_id", "slot_id", "start_time", "end_time", "status", "created_at"],
    [[str(r[0]), str(r[1]), str(r[2]), str(r[3]), r[4], r[5], q(r[6]), r[7]] for r in reservations])
ins("entry_logs", ["entry_id", "vehicle_id", "slot_id", "res_id", "entry_time", "gate_staff"],
    [[str(e[0]), str(e[1]), str(e[2]), "NULL" if e[3] is None else str(e[3]), e[4], str(e[5])] for e in entries])
ins("exit_logs", ["exit_id", "entry_id", "exit_time", "fee"],
    [[str(x[0]), str(x[1]), x[2], str(x[3])] for x in exits])

# ---------- visitors & passes ----------
visitors = [(i, f"Visitor {fn}", f"97{random.randint(10000000, 99999999)}", random.choice(regular))
            for i, fn in enumerate(random.sample(first, 15), 1)]
ins("visitors", ["visitor_id", "full_name", "phone", "host_user_id"], [[str(a), q(b), q(c), str(d)] for a, b, c, d in visitors])
passes = []
for i in range(1, 21):
    a = random.randint(-2880, 20 * 1440)
    passes.append([str(i), str(random.randint(1, 15)), q(f"MH{random.randint(1,50):02d}V{random.randint(1000,9999)}"),
                   str(random.randint(1, 4)), t(a), t(a - random.choice([120, 240, 480])), str(random.choice(guards))])
ins("visitor_passes", ["pass_id", "visitor_id", "reg_no", "zone_id", "valid_from", "valid_to", "issued_by"], passes)

# ---------- violations & payments ----------
vtypes = [(1, "Parking in wrong slot type", 200), (2, "Overstay beyond reservation", 150), (3, "No-parking zone", 500),
          (4, "Blocking another vehicle", 300), (5, "Unauthorized EV charger use", 250), (6, "No valid pass", 400)]
ins("violation_types", ["vtype_id", "vtype_name", "fine_amount"], [[str(a), q(b), str(c)] for a, b, c in vtypes])
fine = {a: c for a, b, c in vtypes}
repeat = random.sample(vehicles, 4)                  # a few habitual offenders
viol, pays = [], []
for i in range(1, 51):
    v = random.choice(repeat) if random.random() < 0.45 else random.choice(vehicles)
    vt = random.randint(1, 6)
    st = random.choices(["Paid", "Unpaid", "Waived"], [55, 35, 10])[0]
    when = random.randint(60, 45 * 1440)
    viol.append([str(i), str(v[0]), str(vt), str(random.choice(list(usable))), str(random.choice(guards)), t(when), q(st)])
    if st == "Paid":
        pays.append(["NULL", str(i), "NULL", str(fine[vt]), q(random.choice(["UPI", "Card", "Cash"])), t(random.randint(1, max(1, when - 30)))])  # paid after the violation, never in the future
for x in exits:
    if random.random() < 0.85:
        pays.append(["NULL", "NULL", str(x[0]), str(x[3]), q(random.choice(["UPI", "UPI", "Card", "Cash"])), x[2]])
ins("violations", ["violation_id", "vehicle_id", "vtype_id", "slot_id", "reported_by", "violation_time", "status"], viol)
ins("payments", ["payment_id", "violation_id", "exit_id", "amount", "method", "paid_at"], pays)

header = "-- AUTO-GENERATED by generate_seed.py. Load AFTER 01_schema.sql and BEFORE 03_programmability.sql\nUSE smart_parking;\n\n"
total = len(users) + len(vehicles) + 4 + len(slots) + len(reservations) + len(entries) + len(exits) + 15 + 20 + 6 + len(viol) + len(pays)
pathlib.Path(__file__).with_name("02_seed_data.sql").write_text(header + "\n".join(out) + f"\n-- total rows: {total}\n", encoding="utf-8")
print("rows:", total)
assert total >= 200
