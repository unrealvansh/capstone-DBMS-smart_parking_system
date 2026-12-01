-- =====================================================================
-- Phase 5: Complex SQL query set (CO2)
-- joins (inner/outer/self/cross), subqueries (nested + correlated), set operations,
-- views, CTEs (incl. recursive), window functions, EXPLAIN for index justification
-- =====================================================================
USE smart_parking;

-- Q1. Currently available slots by zone (VIEW)
SELECT * FROM v_current_availability ORDER BY zone_id, slot_type;

-- Q2. Slots free for a requested interval: Car slots in Zone B tomorrow 10:00-12:00 (FUNCTION in WHERE)
SELECT s.slot_code, z.zone_name
FROM parking_slots s JOIN parking_zones z ON z.zone_id = s.zone_id
WHERE z.zone_id = 2 AND s.slot_type = 'Car'
  AND fn_slot_is_free(s.slot_id, CURDATE() + INTERVAL 1 DAY + INTERVAL 10 HOUR,
                                 CURDATE() + INTERVAL 1 DAY + INTERVAL 12 HOUR) = 1;

-- Q3. Average parking duration per zone and vehicle type (INNER JOIN + aggregate)
SELECT z.zone_name, v.vehicle_type,
       ROUND(AVG(TIMESTAMPDIFF(MINUTE, e.entry_time, x.exit_time))) AS avg_minutes,
       COUNT(*) AS visits
FROM entry_logs e
JOIN exit_logs x     ON x.entry_id = e.entry_id
JOIN vehicles v      ON v.vehicle_id = e.vehicle_id
JOIN parking_slots s ON s.slot_id = e.slot_id
JOIN parking_zones z ON z.zone_id = s.zone_id
GROUP BY z.zone_name, v.vehicle_type
ORDER BY z.zone_name, avg_minutes DESC;

-- Q4. Rank zones by utilization (WINDOW: RANK + DENSE_RANK on a VIEW)
SELECT zone_name, visits, utilization_pct,
       RANK()       OVER (ORDER BY utilization_pct DESC) AS util_rank,
       DENSE_RANK() OVER (ORDER BY visits DESC)          AS visit_rank
FROM v_zone_utilization_30d;

-- Q5. Peak parking hours (CTE + window): entries per hour of day, ranked
WITH hourly AS (
    SELECT HOUR(entry_time) AS hr, COUNT(*) AS entries
    FROM entry_logs
    WHERE entry_time >= NOW() - INTERVAL 30 DAY
    GROUP BY HOUR(entry_time)
)
SELECT hr, entries,
       RANK() OVER (ORDER BY entries DESC) AS peak_rank,
       ROUND(100 * entries / SUM(entries) OVER (), 1) AS pct_of_day
FROM hourly
ORDER BY peak_rank
LIMIT 5;

-- Q6. Hourly demand per zone with running total (CTE + SUM OVER PARTITION + LAG)
WITH zone_hour AS (
    SELECT z.zone_name, HOUR(e.entry_time) AS hr, COUNT(*) AS entries
    FROM entry_logs e
    JOIN parking_slots s ON s.slot_id = e.slot_id
    JOIN parking_zones z ON z.zone_id = s.zone_id
    GROUP BY z.zone_name, HOUR(e.entry_time)
)
SELECT zone_name, hr, entries,
       SUM(entries) OVER (PARTITION BY zone_name ORDER BY hr) AS running_total,
       entries - LAG(entries, 1, 0) OVER (PARTITION BY zone_name ORDER BY hr) AS change_vs_prev_hour
FROM zone_hour
ORDER BY zone_name, hr;

-- Q7. Repeat violators: vehicles with 3+ violations (GROUP BY / HAVING)
SELECT v.reg_no, u.full_name, COUNT(*) AS violations, SUM(vt.fine_amount) AS total_fines
FROM violations vi
JOIN vehicles v         ON v.vehicle_id = vi.vehicle_id
JOIN users u            ON u.user_id = v.owner_id
JOIN violation_types vt ON vt.vtype_id = vi.vtype_id
GROUP BY v.reg_no, u.full_name
HAVING COUNT(*) >= 3
ORDER BY violations DESC;

-- Q8. Repeat violators using a CORRELATED subquery: vehicles whose violation count is
--     above the average count of all vehicles that have violations
SELECT v.reg_no,
       (SELECT COUNT(*) FROM violations vi WHERE vi.vehicle_id = v.vehicle_id) AS cnt
FROM vehicles v
WHERE (SELECT COUNT(*) FROM violations vi WHERE vi.vehicle_id = v.vehicle_id) >
      (SELECT AVG(c) FROM (SELECT COUNT(*) AS c FROM violations GROUP BY vehicle_id) t)
ORDER BY cnt DESC;

-- Q9. Users who reserve but do not enter (no-shows) - NOT EXISTS
SELECT u.full_name, u.email, COUNT(*) AS no_show_reservations
FROM reservations r
JOIN users u ON u.user_id = r.user_id
WHERE r.status IN ('NoShow', 'Completed')
  AND NOT EXISTS (SELECT 1 FROM entry_logs e WHERE e.res_id = r.res_id)
GROUP BY u.user_id, u.full_name, u.email
ORDER BY no_show_reservations DESC;

-- Q10. SET OPERATION (UNION): every vehicle that interacted with zone C, either by reservation or by violation
SELECT v.reg_no, 'reservation' AS source FROM reservations r
  JOIN vehicles v ON v.vehicle_id = r.vehicle_id JOIN parking_slots s ON s.slot_id = r.slot_id WHERE s.zone_id = 3
UNION
SELECT v.reg_no, 'violation' FROM violations vi
  JOIN vehicles v ON v.vehicle_id = vi.vehicle_id JOIN parking_slots s ON s.slot_id = vi.slot_id WHERE s.zone_id = 3;

-- Q11. SET OPERATIONS (INTERSECT / EXCEPT, MySQL 8.0.31+): vehicles that reserved AND got a violation,
--      and vehicles that reserved but NEVER got a violation
SELECT vehicle_id FROM reservations
INTERSECT
SELECT vehicle_id FROM violations;

SELECT vehicle_id FROM reservations
EXCEPT
SELECT vehicle_id FROM violations;

-- Q11b. Same as INTERSECT for older MySQL (IN subquery) -- useful if your lab has 8.0.30 or older
SELECT DISTINCT vehicle_id FROM reservations WHERE vehicle_id IN (SELECT vehicle_id FROM violations);

-- Q12. LEFT OUTER JOIN: every slot with its number of visits in the last 7 days (0 if never used)
SELECT s.slot_code, s.status, COUNT(e.entry_id) AS visits_7d
FROM parking_slots s
LEFT JOIN entry_logs e ON e.slot_id = s.slot_id AND e.entry_time >= NOW() - INTERVAL 7 DAY
GROUP BY s.slot_id, s.slot_code, s.status
ORDER BY visits_7d, s.slot_code;

-- Q13. Slots whose utilization is below their zone's average (nested subquery in derived table)
WITH slot_use AS (
    SELECT s.slot_id, s.slot_code, s.zone_id,
           COALESCE(SUM(TIMESTAMPDIFF(MINUTE, e.entry_time, x.exit_time)), 0) AS minutes_used
    FROM parking_slots s
    LEFT JOIN entry_logs e ON e.slot_id = s.slot_id
    LEFT JOIN exit_logs x  ON x.entry_id = e.entry_id
    GROUP BY s.slot_id, s.slot_code, s.zone_id
)
SELECT su.slot_code, su.minutes_used, ROUND(za.avg_minutes) AS zone_avg
FROM slot_use su
JOIN (SELECT zone_id, AVG(minutes_used) AS avg_minutes FROM slot_use GROUP BY zone_id) za
  ON za.zone_id = su.zone_id
WHERE su.minutes_used < za.avg_minutes
ORDER BY su.zone_id, su.minutes_used;

-- Q14. SELF JOIN: pairs of vehicles owned by the same user
SELECT u.full_name, a.reg_no AS vehicle_1, b.reg_no AS vehicle_2
FROM vehicles a
JOIN vehicles b ON a.owner_id = b.owner_id AND a.vehicle_id < b.vehicle_id
JOIN users u    ON u.user_id = a.owner_id;

-- Q15. CROSS JOIN: zone x slot-type capacity matrix (shows 0 where a zone has no slot of a type)
SELECT z.zone_name, t.slot_type,
       (SELECT COUNT(*) FROM parking_slots s WHERE s.zone_id = z.zone_id AND s.slot_type = t.slot_type) AS slots
FROM parking_zones z
CROSS JOIN (SELECT 'Car' AS slot_type UNION SELECT 'Bike' UNION SELECT 'EV') t
ORDER BY z.zone_name, t.slot_type;

-- Q16. Monthly/daily revenue with 7-day moving average (window frame)
WITH daily AS (
    SELECT DATE(paid_at) AS day,
           SUM(CASE WHEN exit_id IS NOT NULL THEN amount ELSE 0 END)      AS parking_fees,
           SUM(CASE WHEN violation_id IS NOT NULL THEN amount ELSE 0 END) AS fines
    FROM payments GROUP BY DATE(paid_at)
)
SELECT day, parking_fees, fines,
       ROUND(AVG(parking_fees + fines) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 2) AS moving_avg_7d
FROM daily ORDER BY day;

-- Q17. RECURSIVE CTE: occupancy for every hour of yesterday (hours with 0 cars still appear)
WITH RECURSIVE hours AS (
    SELECT CAST(CURDATE() - INTERVAL 1 DAY AS DATETIME) AS h
    UNION ALL
    SELECT h + INTERVAL 1 HOUR FROM hours WHERE h < CURDATE() - INTERVAL 1 HOUR
)
SELECT DATE_FORMAT(h, '%H:00') AS hour_slot,
       (SELECT COUNT(*) FROM entry_logs e LEFT JOIN exit_logs x ON x.entry_id = e.entry_id
        WHERE e.entry_time < h + INTERVAL 1 HOUR AND COALESCE(x.exit_time, NOW()) > h) AS cars_parked
FROM hours;

-- Q18. Top-2 most-violated violation types per zone (ROW_NUMBER partitioned)
SELECT * FROM (
    SELECT z.zone_name, vt.vtype_name, COUNT(*) AS cnt,
           ROW_NUMBER() OVER (PARTITION BY z.zone_name ORDER BY COUNT(*) DESC) AS rn
    FROM violations vi
    JOIN violation_types vt ON vt.vtype_id = vi.vtype_id
    JOIN parking_slots s    ON s.slot_id = vi.slot_id
    JOIN parking_zones z    ON z.zone_id = s.zone_id
    GROUP BY z.zone_name, vt.vtype_name
) t WHERE rn <= 2;

-- ---------------------------------------------------------------------
-- INDEX JUSTIFICATION (EXPLAIN). Compare "key" and "rows" columns.
-- ---------------------------------------------------------------------
-- E1. Overlap check uses idx_res_slot_time (type=ref on slot_id, few rows) ...
EXPLAIN SELECT COUNT(*) FROM reservations
WHERE slot_id = 5 AND status = 'Active'
  AND start_time < NOW() + INTERVAL 2 HOUR AND end_time > NOW();
-- ... versus forcing a full scan (rows = whole table):
EXPLAIN SELECT COUNT(*) FROM reservations IGNORE INDEX (idx_res_slot_time)
WHERE slot_id = 5 AND status = 'Active'
  AND start_time < NOW() + INTERVAL 2 HOUR AND end_time > NOW();

-- E2. Time-range report uses idx_entry_time (type=range)
EXPLAIN SELECT COUNT(*) FROM entry_logs WHERE entry_time >= NOW() - INTERVAL 1 DAY;

-- E3. Unpaid fines for one vehicle uses idx_vio_vehicle_st (covers both columns)
EXPLAIN SELECT * FROM violations WHERE vehicle_id = 3 AND status = 'Unpaid';
