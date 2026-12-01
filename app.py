"""Smart Parking Management & Allocation System - Flask front end.
All writes go through stored procedures (or one parameterized INSERT); every query uses
%s placeholders, never string formatting, so user input can't change the SQL (no injection).
Run:  python app.py   ->  http://127.0.0.1:5000   (demo password for every account: pass123)"""
import hashlib, os
from datetime import datetime, timedelta
from functools import wraps

import mysql.connector
from flask import Flask, flash, redirect, render_template, request, session, url_for

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "smart-parking-dev-key")

DB = dict(host=os.environ.get("DB_HOST", "localhost"), port=int(os.environ.get("DB_PORT", 3306)),
          user=os.environ.get("DB_USER", "parking_app"),          # least-privilege account (06_security.sql)
          password=os.environ.get("DB_PASSWORD", "App@12345"),
          database=os.environ.get("DB_NAME", "smart_parking"), autocommit=True)

try:  # CO4 integration: every gate event is also written to MongoDB (optional)
    from pymongo import MongoClient
    events = MongoClient(os.environ.get("MONGO_URI", "mongodb://localhost:27017"),
                         serverSelectionTimeoutMS=500)["smart_parking"]["parking_events"]
except ImportError:
    events = None


def log_event(doc):
    if events is None:
        return
    try:
        events.insert_one({**doc, "ts": datetime.now(), "by": session.get("name")})
    except Exception:  # shortcut: Mongo down must never block the gate; MySQL is the system of record
        pass


def db():
    conn = mysql.connector.connect(**DB)
    cur = conn.cursor(dictionary=True)
    cur.execute("SET @app_user = %s", (session.get("email"),))   # shows up in audit_log
    return conn, cur


def query(sql, args=()):
    conn, cur = db()
    try:
        cur.execute(sql, args)
        return cur.fetchall()
    finally:
        conn.close()


def call(proc, args):
    """Run a stored procedure; returns its args with OUT params filled in."""
    conn, _ = db()
    try:
        return conn.cursor().callproc(proc, args)   # plain cursor -> tuple (a dict cursor returns a dict)
    finally:
        conn.close()


def role_required(*roles):
    def deco(f):
        @wraps(f)
        def wrapper(*a, **kw):
            if "user_id" not in session:
                return redirect(url_for("login"))
            if roles and session["role"] not in roles:
                flash("Access denied for your role.", "danger")
                return redirect(url_for("dashboard"))
            return f(*a, **kw)
        return wrapper
    return deco


def run(action, ok_msg):
    """Execute a DB action; show the procedure's error message (SIGNAL text) on failure."""
    try:
        result = action()
        flash(ok_msg(result) if callable(ok_msg) else ok_msg, "success")
        return True
    except mysql.connector.Error as e:
        flash(e.msg, "danger")
        return False


# ------------------------------------------------------------------ auth
@app.route("/", methods=["GET", "POST"])
@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "POST":
        pw = hashlib.sha256(request.form["password"].encode()).hexdigest()
        rows = query("SELECT user_id, full_name, email, user_type FROM users WHERE email = %s AND password_hash = %s",
                     (request.form["email"], pw))
        if rows:
            u = rows[0]
            session.update(user_id=u["user_id"], name=u["full_name"], email=u["email"],
                           role=u["user_type"] if u["user_type"] in ("Admin", "Security") else "User")
            return redirect(url_for("dashboard"))
        flash("Invalid email or password.", "danger")
    return render_template("login.html")


@app.route("/logout")
def logout():
    session.clear()
    return redirect(url_for("login"))


# ------------------------------------------------------------------ dashboard
@app.route("/dashboard")
@role_required()
def dashboard():
    data = {"availability": query("SELECT zone_name, slot_type, total_slots, available, occupied, maintenance "
                                  "FROM v_current_availability ORDER BY zone_id, slot_type")}
    uid = session["user_id"]
    if session["role"] == "User":
        data["vehicles"] = query("SELECT reg_no, vehicle_type, model FROM vehicles WHERE owner_id = %s", (uid,))
        data["reservations"] = query(
            "SELECT r.res_id, s.slot_code, z.zone_name, v.reg_no, r.start_time, r.end_time, r.status "
            "FROM reservations r JOIN parking_slots s ON s.slot_id = r.slot_id "
            "JOIN parking_zones z ON z.zone_id = s.zone_id JOIN vehicles v ON v.vehicle_id = r.vehicle_id "
            "WHERE r.user_id = %s ORDER BY r.start_time DESC LIMIT 15", (uid,))
        data["fines"] = query("SELECT violation_id, reg_no, vtype_name, fine_amount, violation_time "
                              "FROM v_unpaid_violations WHERE reg_no IN "
                              "(SELECT reg_no FROM vehicles WHERE owner_id = %s)", (uid,))
    else:
        data["parked"] = query("SELECT reg_no, vehicle_type, slot_code, zone_name, entry_time, minutes_inside "
                               "FROM v_currently_parked ORDER BY entry_time")
    if session["role"] == "Admin":
        data["stats"] = query(
            "SELECT (SELECT COUNT(*) FROM users) users, (SELECT COUNT(*) FROM vehicles) vehicles, "
            "(SELECT COUNT(*) FROM reservations WHERE status='Active') active_bookings, "
            "(SELECT COUNT(*) FROM v_currently_parked) parked_now, "
            "(SELECT COALESCE(SUM(fine_amount),0) FROM v_unpaid_violations) unpaid_fines, "
            "(SELECT COALESCE(SUM(amount),0) FROM payments WHERE DATE(paid_at)=CURDATE()) revenue_today")[0]
        data["audit"] = query("SELECT logged_at, table_name, record_id, action, details FROM audit_log "
                              "ORDER BY log_id DESC LIMIT 10")
    return render_template("dashboard.html", **data)


# ------------------------------------------------------------------ user: reservations
@app.route("/reserve", methods=["GET", "POST"])
@role_required("User")
def reserve():
    uid = session["user_id"]
    if request.method == "POST":
        f = request.form
        start = datetime.strptime(f["date"] + " " + f["time"], "%Y-%m-%d %H:%M")
        end = start + timedelta(hours=int(f["hours"]))
        if f.get("slot_code"):   # user asked for a specific slot
            slot = query("SELECT slot_id FROM parking_slots WHERE slot_code = %s", (f["slot_code"].strip().upper(),))
            run(lambda: call("sp_reserve_slot", (uid, int(f["vehicle_id"]), slot[0]["slot_id"] if slot else 0, start, end, 0)),
                lambda r: f"Booked {f['slot_code'].upper()} (reservation #{r[5]}).")
        else:                    # dynamic allocation
            run(lambda: call("sp_allocate_slot", (uid, int(f["vehicle_id"]), int(f["zone_id"]), start, end, 0, "")),
                lambda r: f"Allocated slot {r[6]} (reservation #{r[5]}).")
        return redirect(url_for("reserve"))
    return render_template("reserve.html",
                           vehicles=query("SELECT vehicle_id, reg_no, vehicle_type FROM vehicles WHERE owner_id = %s", (uid,)),
                           zones=query("SELECT zone_id, zone_name, hourly_rate FROM parking_zones"),
                           tomorrow=(datetime.now() + timedelta(days=1)).strftime("%Y-%m-%d"))


@app.post("/cancel/<int:res_id>")
@role_required("User")
def cancel(res_id):
    run(lambda: call("sp_cancel_reservation", (res_id, session["user_id"])), "Reservation cancelled.")
    return redirect(url_for("dashboard"))


# ------------------------------------------------------------------ security: gate
@app.route("/gate", methods=["GET", "POST"])
@role_required("Security", "Admin")
def gate():
    if request.method == "POST":
        f, staff = request.form, session["user_id"]
        reg = f["reg_no"].strip().upper()
        if f["action"] == "entry":
            if run(lambda: call("sp_vehicle_entry", (reg, staff, 0, "")), lambda r: f"{reg} entered - go to slot {r[3]}."):
                log_event({"type": "entry", "reg_no": reg})
        elif f["action"] == "exit":
            if run(lambda: call("sp_vehicle_exit", (reg, f["method"], staff, 0)),
                   lambda r: f"{reg} exited - fee Rs.{r[3]} paid by {f['method']}."):
                log_event({"type": "exit", "reg_no": reg, "payment": f["method"]})
        elif f["action"] == "violation":
            veh = query("SELECT vehicle_id FROM vehicles WHERE reg_no = %s", (reg,))
            if veh:
                conn, cur = db()
                try:
                    ok = run(lambda: cur.execute("INSERT INTO violations (vehicle_id, vtype_id, reported_by, violation_time) "
                                            "VALUES (%s, %s, %s, NOW())", (veh[0]["vehicle_id"], int(f["vtype_id"]), staff)),
                        f"Violation recorded for {reg}.")
                finally:
                    conn.close()
                if ok:
                    log_event({"type": "violation", "reg_no": reg, "vtype_id": int(f["vtype_id"]), "note": f.get("note", "")})
            else:
                flash("Unknown vehicle.", "danger")
        return redirect(url_for("gate"))
    return render_template("gate.html",
                           parked=query("SELECT reg_no, slot_code, zone_name, entry_time, minutes_inside "
                                        "FROM v_currently_parked ORDER BY entry_time"),
                           vtypes=query("SELECT vtype_id, vtype_name, fine_amount FROM violation_types"))


@app.route("/violations", methods=["GET", "POST"])
@role_required("Security", "Admin")
def violations():
    if request.method == "POST":
        run(lambda: call("sp_pay_violation", (int(request.form["violation_id"]), request.form["method"])), "Fine collected.")
        return redirect(url_for("violations"))
    return render_template("violations.html", rows=query("SELECT * FROM v_unpaid_violations ORDER BY violation_time DESC"))


# ------------------------------------------------------------------ admin: reports
REPORTS = [
    ("Zone utilization ranking (last 30 days)",
     "SELECT zone_name, visits, utilization_pct, RANK() OVER (ORDER BY utilization_pct DESC) AS `rank` "
     "FROM v_zone_utilization_30d"),
    ("Peak parking hours",
     "WITH hourly AS (SELECT HOUR(entry_time) hr, COUNT(*) entries FROM entry_logs "
     "WHERE entry_time >= NOW() - INTERVAL 30 DAY GROUP BY HOUR(entry_time)) "
     "SELECT CONCAT(LPAD(hr,2,'0'),':00') AS hour, entries, RANK() OVER (ORDER BY entries DESC) AS peak_rank "
     "FROM hourly ORDER BY peak_rank LIMIT 5"),
    ("Average parking duration by zone",
     "SELECT z.zone_name, ROUND(AVG(TIMESTAMPDIFF(MINUTE, e.entry_time, x.exit_time))) AS avg_minutes "
     "FROM entry_logs e JOIN exit_logs x ON x.entry_id = e.entry_id JOIN parking_slots s ON s.slot_id = e.slot_id "
     "JOIN parking_zones z ON z.zone_id = s.zone_id GROUP BY z.zone_name"),
    ("Repeat violators (3+ violations)",
     "SELECT v.reg_no, u.full_name, COUNT(*) AS violations, SUM(vt.fine_amount) AS total_fines "
     "FROM violations vi JOIN vehicles v ON v.vehicle_id = vi.vehicle_id JOIN users u ON u.user_id = v.owner_id "
     "JOIN violation_types vt ON vt.vtype_id = vi.vtype_id GROUP BY v.reg_no, u.full_name "
     "HAVING COUNT(*) >= 3 ORDER BY violations DESC"),
    ("Users who reserve but do not come (no-shows)",
     "SELECT u.full_name, COUNT(*) AS no_shows FROM reservations r JOIN users u ON u.user_id = r.user_id "
     "WHERE r.status = 'NoShow' GROUP BY u.user_id, u.full_name ORDER BY no_shows DESC LIMIT 10"),
    ("Revenue - last 7 days",
     "SELECT DATE(paid_at) AS day, SUM(exit_id IS NOT NULL) AS fee_payments, "
     "SUM(CASE WHEN exit_id IS NOT NULL THEN amount ELSE 0 END) AS parking_fees, "
     "SUM(CASE WHEN violation_id IS NOT NULL THEN amount ELSE 0 END) AS fines "
     "FROM payments WHERE paid_at >= CURDATE() - INTERVAL 7 DAY GROUP BY DATE(paid_at) ORDER BY day"),
]


@app.route("/reports", methods=["GET", "POST"])
@role_required("Admin")
def reports():
    if request.method == "POST":   # cursor procedure
        run(lambda: call("sp_mark_no_shows", (0,)), lambda r: f"{r[0]} reservation(s) marked as no-show.")
        return redirect(url_for("reports"))
    return render_template("reports.html", reports=[(t, query(sql)) for t, sql in REPORTS])


if __name__ == "__main__":
    app.run(debug=True)
