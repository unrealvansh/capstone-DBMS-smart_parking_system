"""Automated test cases: positive, negative, integrity, transaction, concurrency, SQL injection.
Needs a loaded database (sql/01..03). Uses an admin account because it also tries raw
INSERTs that the app account is not allowed to do.
Run:  python tests/run_tests.py          (env: DB_HOST DB_PORT DB_USER DB_PASSWORD)"""
import os, random, threading
from datetime import date, datetime, timedelta

import mysql.connector

CFG = dict(host=os.environ.get("DB_HOST", "localhost"), port=int(os.environ.get("DB_PORT", 3306)),
           user=os.environ.get("DB_USER", "root"), password=os.environ.get("DB_PASSWORD", ""),
           database="smart_parking", autocommit=True)
passed = failed = 0


def check(name, ok, detail=""):
    global passed, failed
    passed, failed = passed + ok, failed + (not ok)
    print(f"[{'PASS' if ok else 'FAIL'}] {name}" + (f"  -> {detail}" if detail else ""))


def conn():
    return mysql.connector.connect(**CFG)


def one(sql, args=()):
    c = conn(); cur = c.cursor(); cur.execute(sql, args); r = cur.fetchall(); c.close(); return r


def error_of(fn):
    """Run fn; return (errno, msg) of the MySQL error it raised, or None."""
    try:
        fn(); return None
    except mysql.connector.Error as e:
        return e.errno, e.msg


def proc(name, args):
    c = conn()
    try:
        return c.cursor().callproc(name, args)
    finally:
        c.close()


def execute(sql, args=()):
    c = conn()
    try:
        c.cursor().execute(sql, args)
    finally:
        c.close()


# a random far-future day so repeated runs never collide with earlier test bookings
DAY = datetime.combine(date.today() + timedelta(days=random.randint(400, 4000)), datetime.min.time())
cars = one("SELECT vehicle_id, owner_id FROM vehicles WHERE vehicle_type = 'Car' ORDER BY vehicle_id")
bike = one("SELECT vehicle_id, owner_id FROM vehicles WHERE vehicle_type = 'Bike' LIMIT 1")[0]
slot_a01 = one("SELECT slot_id FROM parking_slots WHERE slot_code = 'A-01'")[0][0]
at = lambda h: DAY + timedelta(hours=h)

print(f"--- test day: {DAY.date()} ---")
# ---------------- positive ----------------
r = proc("sp_reserve_slot", (cars[0][1], cars[0][0], slot_a01, at(10), at(12), 0))
check("P1 book A-01 10:00-12:00", r[5] is not None, f"res #{r[5]}")
r = proc("sp_allocate_slot", (cars[1][1], cars[1][0], 2, at(9), at(11), 0, ""))
check("P2 dynamic allocation in Zone B", r[6] is not None, f"slot {r[6]}")
r = proc("sp_reserve_slot", (cars[2][1], cars[2][0], slot_a01, at(12), at(14), 0))
check("P3 touching interval 12:00-14:00 accepted", r[5] is not None)

# ---------------- negative / business rules ----------------
e = error_of(lambda: proc("sp_reserve_slot", (cars[3][1], cars[3][0], slot_a01, at(11), at(13), 0)))
check("N1 overlapping 11:00-13:00 rejected", e and "not available" in e[1], e and e[1])
e = error_of(lambda: execute("INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time) "
                             "VALUES (%s,%s,%s,%s,%s)", (cars[3][1], cars[3][0], slot_a01, at(11), at(13))))
check("N2 raw INSERT bypassing procedure stopped by trigger", e and "overlapping" in e[1], e and e[1])
e = error_of(lambda: execute("INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time) "
                             "VALUES (%s,%s,%s,%s,%s)", (bike[1], bike[0], slot_a01, at(15), at(16))))
check("N3 bike into car slot rejected by trigger", e and "type" in e[1], e and e[1])
e = error_of(lambda: proc("sp_reserve_slot", (cars[0][1], cars[1][0], slot_a01, at(18), at(19), 0)))
check("N4 booking someone else's vehicle rejected", e is not None and (cars[0][1] != cars[1][1]), e and e[1])
e = error_of(lambda: proc("sp_reserve_slot", (cars[0][1], cars[0][0], slot_a01,
                                              datetime.now() - timedelta(days=1), datetime.now(), 0)))
check("N5 booking in the past rejected", e and "past" in e[1], e and e[1])
e = error_of(lambda: proc("sp_vehicle_exit", ("NOSUCH01", "UPI", 2, 0)))
check("N6 exit of a vehicle not inside rejected", e and "not inside" in e[1], e and e[1])

# ---------------- integrity constraints ----------------
e = error_of(lambda: execute("INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time, status) "
                             "VALUES (%s,%s,%s,%s,%s,'Cancelled')", (cars[0][1], cars[0][0], slot_a01, at(20), at(19))))
check("I1 CHECK end_time > start_time", e and e[0] == 3819, e and e[1])
e = error_of(lambda: execute("INSERT INTO vehicles (reg_no, owner_id, vehicle_type) VALUES ('ZZ99ZZ9999', 999999, 'Car')"))
check("I2 FOREIGN KEY owner must exist", e and e[0] == 1452, e and e[1][:60])
dup = one("SELECT reg_no FROM vehicles LIMIT 1")[0][0]
e = error_of(lambda: execute("INSERT INTO vehicles (reg_no, owner_id, vehicle_type) VALUES (%s, 5, 'Car')", (dup,)))
check("I3 UNIQUE reg_no", e and e[0] == 1062, e and e[1])
e = error_of(lambda: execute("INSERT INTO payments (violation_id, exit_id, amount, method) VALUES (NULL, NULL, 10, 'UPI')"))
check("I4 CHECK payment is for exactly one of fine / parking", e and e[0] == 3819, e and e[1])

# ---------------- transactions ----------------
reg = one("SELECT reg_no FROM vehicles v WHERE vehicle_type='Car' AND fn_outstanding_fine(vehicle_id) <= 1000 "
          "AND NOT EXISTS (SELECT 1 FROM entry_logs e LEFT JOIN exit_logs x ON x.entry_id=e.entry_id "
          "WHERE e.vehicle_id=v.vehicle_id AND x.exit_id IS NULL) ORDER BY vehicle_id DESC LIMIT 1")[0][0]
r = proc("sp_vehicle_entry", (reg, 2, 0, ""))
slot = r[3]
check("T1 entry commits + trigger marks slot Occupied",
      one("SELECT status FROM parking_slots WHERE slot_code=%s", (slot,))[0][0] == "Occupied", f"{reg} -> {slot}")
exits = one("SELECT COUNT(*) FROM exit_logs")[0][0]
e = error_of(lambda: proc("sp_vehicle_exit", (reg, "Bitcoin", 2, 0)))
check("T2 failed payment rolls back the exit",
      e and one("SELECT COUNT(*) FROM exit_logs")[0][0] == exits
      and one("SELECT status FROM parking_slots WHERE slot_code=%s", (slot,))[0][0] == "Occupied", e and e[1])
r = proc("sp_vehicle_exit", (reg, "UPI", 2, 0))
check("T3 exit + payment commit, slot released",
      one("SELECT status FROM parking_slots WHERE slot_code=%s", (slot,))[0][0] == "Available", f"fee Rs.{r[3]}")
vid = one("SELECT violation_id FROM violations WHERE status='Unpaid' LIMIT 1")[0][0]
proc("sp_pay_violation", (vid, "Cash"))
e = error_of(lambda: proc("sp_pay_violation", (vid, "Cash")))
check("T4 same fine cannot be paid twice", e and "settled" in e[1], e and e[1])

# ---------------- concurrency ----------------
def race(n, target):
    barrier, results = threading.Barrier(n), [None] * n
    def worker(i):
        barrier.wait()                        # all threads hit the DB at the same instant
        try:
            results[i] = ("ok", target(i))
        except mysql.connector.Error as ex:
            results[i] = ("err", ex.msg)
    ts = [threading.Thread(target=worker, args=(i,)) for i in range(n)]
    [t.start() for t in ts]; [t.join() for t in ts]
    return results

# C1: 5 users try to book the SAME slot for the SAME time
res = race(5, lambda i: proc("sp_reserve_slot", (cars[i][1], cars[i][0], slot_a01, at(16), at(18), 0))[5])
oks = [r for r in res if r[0] == "ok"]
booked = one("SELECT COUNT(*) FROM reservations WHERE slot_id=%s AND status='Active' AND start_time=%s", (slot_a01, at(16)))[0][0]
check("C1 5 parallel bookings of one slot -> exactly 1 succeeds", len(oks) == 1 and booked == 1,
      f"{len(oks)} ok, {booked} row(s) in DB")

# C2: 10 users ask the system for any car slot in Zone A at the same time
res = race(10, lambda i: proc("sp_allocate_slot", (cars[i][1], cars[i][0], 1, at(7), at(9), 0, ""))[6])
slots = [r[1] for r in res if r[0] == "ok"]
check("C2 10 parallel dynamic allocations -> 10 DIFFERENT slots", len(slots) == 10 and len(set(slots)) == 10,
      ", ".join(sorted(slots)) if slots else res)

# ---------------- SQL injection ----------------
payload = "' OR '1'='1' -- "
c = conn(); cur = c.cursor()
cur.execute("SELECT COUNT(*) FROM users WHERE email = '" + payload + "' AND password_hash = 'x'")   # VULNERABLE way
unsafe = cur.fetchone()[0]
cur.execute("SELECT COUNT(*) FROM users WHERE email = %s AND password_hash = %s", (payload, "x"))   # app's way
safe = cur.fetchone()[0]; c.close()
check("S1 string-built query is injectable (shown for contrast)", unsafe > 0, f"returned {unsafe} users")
check("S2 parameterized query (used in app.py) is not", safe == 0, f"returned {safe} users")

print(f"\n{passed} passed, {failed} failed")
raise SystemExit(1 if failed else 0)
