"""CO4 extension - MongoDB event log for gate activity.

Why MongoDB here and not MySQL: gate events are append-only and their shape varies
(an EV entry has charging data, a violation has camera evidence + tags, a visitor has
pass details). In MySQL that means many NULL columns or extra tables; in MongoDB each
document carries only the fields it needs. Money, slots and bookings stay in MySQL because
they need ACID transactions, foreign keys and locking (double allocation must be impossible).

What this script does:
  1. ETL   - extract last 30 days of entries/exits/violations/visitor passes from MySQL,
             transform each into a flexible JSON document, load into MongoDB
  2. CRUD  - insert / find / update / delete one document
  3. INDEX - compound index on (reg_no, ts) and explain() showing it is used
  4. AGGREGATION pipelines - events per zone, EV energy per zone, top evidence tags
Run:  python nosql/mongo_extension.py      (MySQL env vars as for app.py, MONGO_URI optional)
"""
import os, random
from datetime import datetime
from pprint import pprint

import mysql.connector
from pymongo import ASCENDING, DESCENDING, MongoClient

random.seed(7)
my = mysql.connector.connect(host=os.environ.get("DB_HOST", "localhost"), port=int(os.environ.get("DB_PORT", 3306)),
                             user=os.environ.get("DB_USER", "parking_app"), password=os.environ.get("DB_PASSWORD", "App@12345"),
                             database="smart_parking")
cur = my.cursor(dictionary=True)
col = MongoClient(os.environ.get("MONGO_URI", "mongodb://localhost:27017"))["smart_parking"]["parking_events"]

# ---------------------------------------------------------------- 1. ETL
col.delete_many({"source": "etl"})          # re-runnable; keeps live events written by app.py
docs = []
cur.execute("""SELECT e.entry_id, e.entry_time, x.exit_time, x.fee, v.reg_no, v.vehicle_type, v.model,
                      s.slot_code, z.zone_name
               FROM entry_logs e JOIN vehicles v ON v.vehicle_id = e.vehicle_id
               JOIN parking_slots s ON s.slot_id = e.slot_id JOIN parking_zones z ON z.zone_id = s.zone_id
               LEFT JOIN exit_logs x ON x.entry_id = e.entry_id
               WHERE e.entry_time >= NOW() - INTERVAL 30 DAY""")
for r in cur.fetchall():
    base = {"source": "etl", "reg_no": r["reg_no"], "zone": r["zone_name"], "slot": r["slot_code"],
            "vehicle": {"type": r["vehicle_type"], "model": r["model"]}}
    entry = {**base, "type": "entry", "ts": r["entry_time"], "gate": random.choice(["North", "South"])}
    if r["vehicle_type"] == "EV":           # field only EVs have
        entry["charging"] = {"charger_id": f"CHG-{random.randint(1, 6)}", "kwh": round(random.uniform(4, 30), 1)}
    docs.append(entry)
    if r["exit_time"]:
        docs.append({**base, "type": "exit", "ts": r["exit_time"], "fee": float(r["fee"]),
                     "duration_min": int((r["exit_time"] - r["entry_time"]).total_seconds() // 60)})
cur.execute("""SELECT vi.violation_id, vi.violation_time, v.reg_no, vt.vtype_name, z.zone_name
               FROM violations vi JOIN vehicles v ON v.vehicle_id = vi.vehicle_id
               JOIN violation_types vt ON vt.vtype_id = vi.vtype_id
               LEFT JOIN parking_slots s ON s.slot_id = vi.slot_id LEFT JOIN parking_zones z ON z.zone_id = s.zone_id""")
for r in cur.fetchall():
    docs.append({"source": "etl", "type": "violation", "ts": r["violation_time"], "reg_no": r["reg_no"],
                 "zone": r["zone_name"], "violation": r["vtype_name"],
                 "evidence": {"camera": f"CAM-{random.randint(1, 12):02d}", "images": random.randint(1, 4),
                              "tags": random.sample(["night", "rain", "plate-clear", "plate-blurred", "repeat", "towed"], 2)}})
cur.execute("""SELECT p.pass_id, p.valid_from, p.reg_no, vis.full_name, u.full_name AS host, z.zone_name
               FROM visitor_passes p JOIN visitors vis ON vis.visitor_id = p.visitor_id
               JOIN users u ON u.user_id = vis.host_user_id JOIN parking_zones z ON z.zone_id = p.zone_id""")
for r in cur.fetchall():
    docs.append({"source": "etl", "type": "visitor_pass", "ts": r["valid_from"], "reg_no": r["reg_no"], "zone": r["zone_name"],
                 "visitor": {"name": r["full_name"], "host": r["host"]}})
col.insert_many(docs)
print(f"1. ETL loaded {len(docs)} documents. Example shapes (note the different fields):")
for t in ("entry", "violation", "visitor_pass"):
    pprint(col.find_one({"type": t, **({"charging": {"$exists": True}} if t == "entry" else {})}, {"_id": 0}))

# ---------------------------------------------------------------- 2. CRUD
print("\n2. CRUD")
ins = col.insert_one({"source": "demo", "type": "note", "ts": datetime.now(), "reg_no": "DEMO0001",
                      "text": "Barrier arm stuck at North gate", "severity": "high"})
print("  inserted", ins.inserted_id)
print("  read    ", col.find_one({"_id": ins.inserted_id}, {"_id": 0, "text": 1, "severity": 1}))
col.update_one({"_id": ins.inserted_id}, {"$set": {"severity": "resolved"}, "$push": {"comments": "fixed by maintenance"}})
print("  updated ", col.find_one({"_id": ins.inserted_id}, {"_id": 0, "severity": 1, "comments": 1}))
print("  deleted ", col.delete_one({"_id": ins.inserted_id}).deleted_count, "document")

# ---------------------------------------------------------------- 3. INDEX
col.create_index([("reg_no", ASCENDING), ("ts", DESCENDING)], name="reg_ts")
reg = docs[0]["reg_no"]
plan = col.find({"reg_no": reg}).sort("ts", -1).explain()["queryPlanner"]["winningPlan"]
stage = plan.get("inputStage", plan)
while "inputStage" in stage and stage.get("stage") != "IXSCAN":
    stage = stage["inputStage"]
print(f"\n3. INDEX: history of {reg} uses stage={stage.get('stage')} index={stage.get('indexName')}")

# ---------------------------------------------------------------- 4. AGGREGATION
print("\n4a. Events per zone and type ($group + $sort)")
for d in col.aggregate([{"$match": {"zone": {"$ne": None}}},
                        {"$group": {"_id": {"zone": "$zone", "type": "$type"}, "n": {"$sum": 1}}},
                        {"$sort": {"_id.zone": 1, "n": -1}}]):
    print(f"   {d['_id']['zone']:<22} {d['_id']['type']:<13} {d['n']}")

print("\n4b. EV charging energy per zone (only EV docs have 'charging')")
for d in col.aggregate([{"$match": {"charging": {"$exists": True}}},
                        {"$group": {"_id": "$zone", "sessions": {"$sum": 1}, "total_kwh": {"$sum": "$charging.kwh"},
                                    "avg_kwh": {"$avg": "$charging.kwh"}}},
                        {"$sort": {"total_kwh": -1}}]):
    print(f"   {d['_id']:<22} sessions={d['sessions']:<4} total={d['total_kwh']:.1f} kWh  avg={d['avg_kwh']:.1f}")

print("\n4c. Most common violation evidence tags ($unwind array)")
for d in col.aggregate([{"$match": {"type": "violation"}}, {"$unwind": "$evidence.tags"},
                        {"$group": {"_id": "$evidence.tags", "n": {"$sum": 1}}}, {"$sort": {"n": -1}}, {"$limit": 5}]):
    print(f"   {d['_id']:<15} {d['n']}")

print("\n4d. Busiest hour at the gates ($hour on dates)")
for d in col.aggregate([{"$match": {"type": "entry"}}, {"$group": {"_id": {"$hour": "$ts"}, "n": {"$sum": 1}}},
                        {"$sort": {"n": -1}}, {"$limit": 3}]):
    print(f"   {d['_id']:02d}:00  {d['n']} entries")
my.close()
