-- =====================================================================
-- Phase 3: Functions (3), Stored Procedures (7, one with CURSOR),
--          Triggers (5), Views (4)
-- Load AFTER 02_seed_data.sql (seed rows are historical, so triggers must not re-fire on them)
-- =====================================================================
USE smart_parking;
SET @app_user = NULL;

DELIMITER $$

-- ---------------------------------------------------------------------
-- FUNCTIONS
-- ---------------------------------------------------------------------

-- Parking fee: every started hour is charged, minimum 1 hour.
CREATE FUNCTION fn_parking_fee(p_in DATETIME, p_out DATETIME, p_rate DECIMAL(6,2))
RETURNS DECIMAL(8,2) DETERMINISTIC
BEGIN
    RETURN GREATEST(1, CEIL(TIMESTAMPDIFF(MINUTE, p_in, p_out) / 60)) * p_rate;
END$$

-- Is a slot free for [p_start, p_end)?  Business rules:
--   * Maintenance slots are never free
--   * a slot occupied right now (walk-in) is assumed busy for the next 3 hours
--   * no overlapping ACTIVE reservation (overlap test: s1 < e2 AND e1 > s2)
CREATE FUNCTION fn_slot_is_free(p_slot INT, p_start DATETIME, p_end DATETIME)
RETURNS TINYINT NOT DETERMINISTIC READS SQL DATA
BEGIN
    DECLARE v_status VARCHAR(20);
    SELECT status INTO v_status FROM parking_slots WHERE slot_id = p_slot;
    IF v_status IS NULL OR v_status = 'Maintenance' THEN RETURN 0; END IF;
    IF v_status = 'Occupied' AND p_start < NOW() + INTERVAL 3 HOUR THEN RETURN 0; END IF;
    RETURN NOT EXISTS (SELECT 1 FROM reservations
                       WHERE slot_id = p_slot AND status = 'Active'
                         AND p_start < end_time AND p_end > start_time);
END$$

-- Total unpaid fines of a vehicle (used to block entry above Rs.1000).
CREATE FUNCTION fn_outstanding_fine(p_vehicle INT)
RETURNS DECIMAL(10,2) NOT DETERMINISTIC READS SQL DATA
BEGIN
    RETURN (SELECT COALESCE(SUM(vt.fine_amount), 0)
            FROM violations v JOIN violation_types vt ON vt.vtype_id = v.vtype_id
            WHERE v.vehicle_id = p_vehicle AND v.status = 'Unpaid');
END$$

-- ---------------------------------------------------------------------
-- TRIGGERS
-- ---------------------------------------------------------------------

-- T1: last line of defence against double booking + wrong vehicle type.
-- It first LOCKS the slot row (FOR UPDATE), so two inserts for the same slot run one after
-- the other: the second one waits, then its overlap check sees the first one's booking.
-- (MySQL forbids a locking read on `reservations` itself inside its own trigger - error 1442.)
CREATE TRIGGER trg_res_before_insert BEFORE INSERT ON reservations
FOR EACH ROW
BEGIN
    DECLARE v_clash INT;
    DECLARE v_vtype, v_stype VARCHAR(10);
    SELECT slot_type    INTO v_stype FROM parking_slots WHERE slot_id = NEW.slot_id FOR UPDATE;
    SELECT vehicle_type INTO v_vtype FROM vehicles WHERE vehicle_id = NEW.vehicle_id;
    IF v_vtype <> v_stype THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle type does not match slot type';
    END IF;
    IF NEW.status = 'Active' THEN
        SELECT COUNT(*) INTO v_clash FROM reservations
        WHERE slot_id = NEW.slot_id AND status = 'Active'
          AND NEW.start_time < end_time AND NEW.end_time > start_time;
        IF v_clash > 0 THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Slot already booked for an overlapping interval';
        END IF;
    END IF;
END$$

-- T2: audit every reservation status change.
CREATE TRIGGER trg_res_after_update AFTER UPDATE ON reservations
FOR EACH ROW
BEGIN
    IF OLD.status <> NEW.status THEN
        INSERT INTO audit_log (table_name, record_id, action, details)
        VALUES ('reservations', NEW.res_id, 'STATUS_CHANGE',
                CONCAT(OLD.status, ' -> ', NEW.status, ' by ', COALESCE(@app_user, 'sql')));
    END IF;
END$$

-- T3: vehicle enters -> slot becomes Occupied.
CREATE TRIGGER trg_entry_after_insert AFTER INSERT ON entry_logs
FOR EACH ROW
BEGIN
    UPDATE parking_slots SET status = 'Occupied' WHERE slot_id = NEW.slot_id;
    INSERT INTO audit_log (table_name, record_id, action, details)
    VALUES ('entry_logs', NEW.entry_id, 'ENTRY', CONCAT('slot ', NEW.slot_id, ' by ', COALESCE(@app_user, 'sql')));
END$$

-- T4: vehicle exits -> slot Available again, linked reservation Completed.
CREATE TRIGGER trg_exit_after_insert AFTER INSERT ON exit_logs
FOR EACH ROW
BEGIN
    DECLARE v_slot, v_res INT;
    SELECT slot_id, res_id INTO v_slot, v_res FROM entry_logs WHERE entry_id = NEW.entry_id;
    UPDATE parking_slots SET status = 'Available' WHERE slot_id = v_slot AND status = 'Occupied';
    IF v_res IS NOT NULL THEN
        UPDATE reservations SET status = 'Completed' WHERE res_id = v_res;
    END IF;
END$$

-- T5: audit violations (who reported what).
CREATE TRIGGER trg_violation_after_insert AFTER INSERT ON violations
FOR EACH ROW
BEGIN
    INSERT INTO audit_log (table_name, record_id, action, details)
    VALUES ('violations', NEW.violation_id, 'REPORTED',
            CONCAT('vehicle ', NEW.vehicle_id, ', type ', NEW.vtype_id, ' by ', COALESCE(@app_user, 'sql')));
END$$

-- ---------------------------------------------------------------------
-- PROCEDURES
-- Every write procedure: START TRANSACTION ... COMMIT, and an EXIT HANDLER that
-- ROLLBACKs and re-raises the error, so a failure never leaves half-done changes.
-- Isolation: READ COMMITTED + explicit row locks (FOR UPDATE / SKIP LOCKED). Each statement
-- reads the latest committed data, so after waiting for a lock we never decide on a stale
-- snapshot (under REPEATABLE READ the snapshot could pre-date the other session's commit).
-- ---------------------------------------------------------------------

-- P1: book a SPECIFIC slot (mandatory challenge: A-01 10-12 booked, 11-13 rejected, 12-14 ok).
-- FOR UPDATE on the slot row serialises two sessions booking the same slot:
-- session B waits until A commits, then its overlap check sees A's booking and fails.
CREATE PROCEDURE sp_reserve_slot(IN p_user INT, IN p_vehicle INT, IN p_slot INT,
                                 IN p_start DATETIME, IN p_end DATETIME, OUT p_res_id INT)
BEGIN
    DECLARE v_lock INT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLWARNING BEGIN ROLLBACK; RESIGNAL; END;
    DECLARE CONTINUE HANDLER FOR 1329 BEGIN END;  -- SELECT..INTO found no row: var stays NULL, checked below
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    -- lock FIRST: a second session for the same slot waits here until we COMMIT
    -- and its checks below then see our booking (READ COMMITTED).
    SELECT slot_id INTO v_lock FROM parking_slots WHERE slot_id = p_slot FOR UPDATE;
    IF v_lock IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No such slot';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM vehicles WHERE vehicle_id = p_vehicle AND owner_id = p_user) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle does not belong to this user';
    END IF;
    IF p_start < NOW() - INTERVAL 5 MINUTE THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cannot reserve in the past';
    END IF;
    IF fn_slot_is_free(p_slot, p_start, p_end) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Slot not available for this interval';
    END IF;
    INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time)
    VALUES (p_user, p_vehicle, p_slot, p_start, p_end);
    SET p_res_id = LAST_INSERT_ID();
    COMMIT;
END$$

-- P2: DYNAMIC allocation - system picks the first free slot of the right type in a zone.
-- FOR UPDATE SKIP LOCKED: if session A has locked slot A-01, session B skips it and gets
-- A-02 immediately instead of waiting -> never the same slot, no queueing.
CREATE PROCEDURE sp_allocate_slot(IN p_user INT, IN p_vehicle INT, IN p_zone INT,
                                  IN p_start DATETIME, IN p_end DATETIME,
                                  OUT p_res_id INT, OUT p_slot_code VARCHAR(10))
BEGIN
    DECLARE v_slot INT DEFAULT NULL;
    DECLARE v_type VARCHAR(10);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLWARNING BEGIN ROLLBACK; RESIGNAL; END;
    DECLARE CONTINUE HANDLER FOR 1329 BEGIN END;  -- SELECT..INTO found no row: var stays NULL, checked below
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    SELECT vehicle_type INTO v_type FROM vehicles WHERE vehicle_id = p_vehicle AND owner_id = p_user;
    IF v_type IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle does not belong to this user';
    END IF;
    IF p_start < NOW() - INTERVAL 5 MINUTE THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cannot reserve in the past';
    END IF;
    SELECT slot_id INTO v_slot FROM parking_slots
    WHERE zone_id = p_zone AND slot_type = v_type AND fn_slot_is_free(slot_id, p_start, p_end) = 1
    ORDER BY slot_id LIMIT 1
    FOR UPDATE SKIP LOCKED;
    IF v_slot IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No free slot of this type in the zone for that time';
    END IF;
    INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time)
    VALUES (p_user, p_vehicle, v_slot, p_start, p_end);       -- trigger re-checks overlap
    SET p_res_id = LAST_INSERT_ID();
    SELECT slot_code INTO p_slot_code FROM parking_slots WHERE slot_id = v_slot;
    COMMIT;
END$$

-- P3: gate entry. Uses the vehicle's current reservation if any, otherwise allocates a walk-in slot.
CREATE PROCEDURE sp_vehicle_entry(IN p_reg_no VARCHAR(15), IN p_staff INT,
                                  OUT p_entry_id INT, OUT p_slot_code VARCHAR(10))
BEGIN
    DECLARE v_vehicle, v_res, v_slot INT DEFAULT NULL;
    DECLARE v_type, v_status VARCHAR(20);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLWARNING BEGIN ROLLBACK; RESIGNAL; END;
    DECLARE CONTINUE HANDLER FOR 1329 BEGIN END;  -- SELECT..INTO found no row: var stays NULL, checked below
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    SELECT vehicle_id, vehicle_type INTO v_vehicle, v_type FROM vehicles WHERE reg_no = p_reg_no;
    IF v_vehicle IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Unknown vehicle - issue a visitor pass instead';
    END IF;
    IF EXISTS (SELECT 1 FROM entry_logs e LEFT JOIN exit_logs x ON x.entry_id = e.entry_id
               WHERE e.vehicle_id = v_vehicle AND x.exit_id IS NULL) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle is already inside';
    END IF;
    IF fn_outstanding_fine(v_vehicle) > 1000 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Entry blocked: unpaid fines above Rs.1000';
    END IF;

    SELECT res_id, slot_id INTO v_res, v_slot FROM reservations
    WHERE vehicle_id = v_vehicle AND status = 'Active'
      AND NOW() BETWEEN start_time - INTERVAL 30 MINUTE AND end_time
    ORDER BY start_time LIMIT 1;

    IF v_slot IS NOT NULL THEN
        SELECT status INTO v_status FROM parking_slots WHERE slot_id = v_slot FOR UPDATE;
        IF v_status <> 'Available' THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Reserved slot is not free - contact admin';
        END IF;
    ELSE   -- walk-in: Available slot with no reservation in the next 3 hours
        SELECT slot_id INTO v_slot FROM parking_slots
        WHERE slot_type = v_type AND status = 'Available'
          AND fn_slot_is_free(slot_id, NOW(), NOW() + INTERVAL 3 HOUR) = 1
        ORDER BY zone_id, slot_id LIMIT 1
        FOR UPDATE SKIP LOCKED;
        IF v_slot IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Parking full for this vehicle type';
        END IF;
    END IF;

    INSERT INTO entry_logs (vehicle_id, slot_id, res_id, entry_time, gate_staff)
    VALUES (v_vehicle, v_slot, v_res, NOW(), p_staff);           -- trigger marks Occupied
    SET p_entry_id = LAST_INSERT_ID();
    SELECT slot_code INTO p_slot_code FROM parking_slots WHERE slot_id = v_slot;
    COMMIT;
END$$

-- P4: gate exit = exit log + fee payment as ONE transaction, with a SAVEPOINT.
--   * payment fails (e.g. invalid method) -> whole exit rolls back, slot stays Occupied
--   * overstay fine fails -> ROLLBACK TO SAVEPOINT only; exit + payment still commit
CREATE PROCEDURE sp_vehicle_exit(IN p_reg_no VARCHAR(15), IN p_method VARCHAR(10), IN p_staff INT,
                                 OUT p_fee DECIMAL(8,2))
BEGIN
    DECLARE v_entry, v_res, v_slot, v_vehicle, v_exit INT DEFAULT NULL;
    DECLARE v_in DATETIME;
    DECLARE v_rate DECIMAL(6,2);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLWARNING BEGIN ROLLBACK; RESIGNAL; END;
    DECLARE CONTINUE HANDLER FOR 1329 BEGIN END;  -- SELECT..INTO found no row: var stays NULL, checked below
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    SELECT e.entry_id, e.res_id, e.slot_id, e.vehicle_id, e.entry_time, z.hourly_rate
      INTO v_entry, v_res, v_slot, v_vehicle, v_in, v_rate
    FROM entry_logs e
    JOIN vehicles v       ON v.vehicle_id = e.vehicle_id
    JOIN parking_slots s  ON s.slot_id = e.slot_id
    JOIN parking_zones z  ON z.zone_id = s.zone_id
    LEFT JOIN exit_logs x ON x.entry_id = e.entry_id
    WHERE v.reg_no = p_reg_no AND x.exit_id IS NULL
    FOR UPDATE OF e;                                   -- two gates can't exit the same visit
    IF v_entry IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Vehicle is not inside';
    END IF;

    SET p_fee = fn_parking_fee(v_in, NOW(), v_rate);
    INSERT INTO exit_logs (entry_id, exit_time, fee) VALUES (v_entry, NOW(), p_fee);  -- trigger frees slot
    SET v_exit = LAST_INSERT_ID();
    IF p_method NOT IN ('UPI', 'Card', 'Cash') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment failed: invalid payment method';
    END IF;
    INSERT INTO payments (exit_id, amount, method) VALUES (v_exit, p_fee, p_method);  -- after exit row: failure undoes exit too

    SAVEPOINT before_fine;
    BEGIN
        DECLARE CONTINUE HANDLER FOR SQLEXCEPTION ROLLBACK TO SAVEPOINT before_fine;
        IF v_res IS NOT NULL AND
           NOW() > (SELECT end_time FROM reservations WHERE res_id = v_res) + INTERVAL 15 MINUTE THEN
            INSERT INTO violations (vehicle_id, vtype_id, slot_id, reported_by, violation_time)
            VALUES (v_vehicle, 2, v_slot, p_staff, NOW());                            -- Overstay
        END IF;
    END;
    COMMIT;
END$$

-- P5: pay a fine. Row lock + status check stops two cashiers collecting the same fine twice.
CREATE PROCEDURE sp_pay_violation(IN p_violation INT, IN p_method VARCHAR(10))
BEGIN
    DECLARE v_status VARCHAR(10);
    DECLARE v_amount DECIMAL(8,2);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLWARNING BEGIN ROLLBACK; RESIGNAL; END;
    DECLARE CONTINUE HANDLER FOR 1329 BEGIN END;  -- SELECT..INTO found no row: var stays NULL, checked below
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    SELECT v.status, vt.fine_amount INTO v_status, v_amount
    FROM violations v JOIN violation_types vt ON vt.vtype_id = v.vtype_id
    WHERE v.violation_id = p_violation
    FOR UPDATE OF v;
    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No such violation';
    ELSEIF v_status <> 'Unpaid' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Violation already settled';
    END IF;
    IF p_method NOT IN ('UPI', 'Card', 'Cash') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment failed: invalid payment method';
    END IF;
    INSERT INTO payments (violation_id, amount, method) VALUES (p_violation, v_amount, p_method);
    UPDATE violations SET status = 'Paid' WHERE violation_id = p_violation;
    COMMIT;
END$$

-- P6: cancel own reservation (only Active, only before it starts).
CREATE PROCEDURE sp_cancel_reservation(IN p_res INT, IN p_user INT)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION, SQLWARNING BEGIN ROLLBACK; RESIGNAL; END;
    DECLARE CONTINUE HANDLER FOR 1329 BEGIN END;  -- SELECT..INTO found no row: var stays NULL, checked below
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    UPDATE reservations SET status = 'Cancelled'
    WHERE res_id = p_res AND user_id = p_user AND status = 'Active' AND start_time > NOW();
    IF ROW_COUNT() = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Reservation cannot be cancelled';
    END IF;
    COMMIT;
END$$

-- P7: CURSOR demo - walk through Active reservations whose start passed 30+ min ago with
-- no entry, mark each NoShow (trigger T2 audits each one). Returns how many were marked.
CREATE PROCEDURE sp_mark_no_shows(OUT p_count INT)
BEGIN
    DECLARE v_done INT DEFAULT 0;
    DECLARE v_res INT;
    DECLARE cur CURSOR FOR
        SELECT r.res_id FROM reservations r
        WHERE r.status = 'Active' AND r.start_time < NOW() - INTERVAL 30 MINUTE
          AND NOT EXISTS (SELECT 1 FROM entry_logs e WHERE e.res_id = r.res_id);
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    SET p_count = 0;
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_res;
        IF v_done = 1 THEN LEAVE read_loop; END IF;
        UPDATE reservations SET status = 'NoShow' WHERE res_id = v_res;
        SET p_count = p_count + 1;
    END LOOP;
    CLOSE cur;
    COMMIT;
END$$

DELIMITER ;

-- ---------------------------------------------------------------------
-- VIEWS
-- ---------------------------------------------------------------------

-- Live availability per zone & slot type (used on the dashboard).
CREATE OR REPLACE VIEW v_current_availability AS
SELECT z.zone_id, z.zone_name, s.slot_type,
       COUNT(*)                                        AS total_slots,
       SUM(s.status = 'Available')                     AS available,
       SUM(s.status = 'Occupied')                      AS occupied,
       SUM(s.status = 'Maintenance')                   AS maintenance
FROM parking_zones z JOIN parking_slots s ON s.zone_id = z.zone_id
GROUP BY z.zone_id, z.zone_name, s.slot_type;

-- Vehicles inside right now.
CREATE OR REPLACE VIEW v_currently_parked AS
SELECT e.entry_id, v.reg_no, v.vehicle_type, u.full_name AS owner, s.slot_code, z.zone_name,
       e.entry_time, TIMESTAMPDIFF(MINUTE, e.entry_time, NOW()) AS minutes_inside
FROM entry_logs e
JOIN vehicles v      ON v.vehicle_id = e.vehicle_id
JOIN users u         ON u.user_id = v.owner_id
JOIN parking_slots s ON s.slot_id = e.slot_id
JOIN parking_zones z ON z.zone_id = s.zone_id
LEFT JOIN exit_logs x ON x.entry_id = e.entry_id
WHERE x.exit_id IS NULL;

-- Outstanding fines.
CREATE OR REPLACE VIEW v_unpaid_violations AS
SELECT vi.violation_id, v.reg_no, u.full_name AS owner, vt.vtype_name, vt.fine_amount, vi.violation_time
FROM violations vi
JOIN vehicles v         ON v.vehicle_id = vi.vehicle_id
JOIN users u            ON u.user_id = v.owner_id
JOIN violation_types vt ON vt.vtype_id = vi.vtype_id
WHERE vi.status = 'Unpaid';

-- Zone utilization over the last 30 days = parked minutes / (slots x operating minutes x 30 days).
CREATE OR REPLACE VIEW v_zone_utilization_30d AS
SELECT z.zone_id, z.zone_name,
       COUNT(e.entry_id) AS visits,
       ROUND(100 * COALESCE(SUM(TIMESTAMPDIFF(MINUTE, e.entry_time, COALESCE(x.exit_time, NOW()))), 0)
             / ((SELECT COUNT(*) FROM parking_slots s2 WHERE s2.zone_id = z.zone_id)
                * 30 * TIME_TO_SEC(TIMEDIFF(z.close_time, z.open_time)) / 60), 2) AS utilization_pct
FROM parking_zones z
LEFT JOIN parking_slots s ON s.zone_id = z.zone_id
LEFT JOIN entry_logs e    ON e.slot_id = s.slot_id AND e.entry_time >= NOW() - INTERVAL 30 DAY
LEFT JOIN exit_logs x     ON x.entry_id = e.entry_id
GROUP BY z.zone_id, z.zone_name;
