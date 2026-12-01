-- =====================================================================
-- Phase 4: Transaction scenarios (CO3) - COMMIT / ROLLBACK / SAVEPOINT
-- Some statements FAIL ON PURPOSE. Run with --force so the script continues:
--     mysql -u root -p --force smart_parking < sql/04_transactions.sql
--     (PowerShell: cmd /c "mysql -u root -p --force smart_parking < sql\04_transactions.sql")
--     ("source" does NOT work here: it stops at the first error even with --force)
-- (In MySQL Workbench: run statement-by-statement with Ctrl+Enter.)
-- Two-session concurrency demo: see 04b_concurrency_two_sessions.sql
-- =====================================================================
USE smart_parking;
SET @app_user = 'demo-script';

-- Pick a Car owner and two Bike owners to work with
SELECT vehicle_id, owner_id, reg_no INTO @car, @car_owner, @car_reg FROM vehicles WHERE vehicle_type = 'Car' ORDER BY vehicle_id LIMIT 1;
SELECT vehicle_id, owner_id INTO @car2, @car2_owner FROM vehicles WHERE vehicle_type = 'Car' ORDER BY vehicle_id LIMIT 1 OFFSET 1;
SET @day = CURDATE() + INTERVAL 3 DAY;          -- a day with no seed bookings
SET @slot = (SELECT slot_id FROM parking_slots WHERE slot_code = 'A-01');

-- ---------------------------------------------------------------------
-- SCENARIO 1  (MANDATORY CHALLENGE) Overlap prevention on slot A-01
--   10:00-12:00 booked  -> 11:00-13:00 REJECTED  -> 12:00-14:00 ACCEPTED
-- ---------------------------------------------------------------------
CALL sp_reserve_slot(@car_owner, @car, @slot, @day + INTERVAL 10 HOUR, @day + INTERVAL 12 HOUR, @r1);
SELECT @r1 AS booked_10_to_12;

CALL sp_reserve_slot(@car2_owner, @car2, @slot, @day + INTERVAL 11 HOUR, @day + INTERVAL 13 HOUR, @r2);
-- expected: ERROR 1644 (45000): Slot not available for this interval

CALL sp_reserve_slot(@car2_owner, @car2, @slot, @day + INTERVAL 12 HOUR, @day + INTERVAL 14 HOUR, @r3);
SELECT @r3 AS booked_12_to_14;   -- touching intervals are fine: 12:00 end == 12:00 start

-- Even a raw INSERT that bypasses the procedure is stopped by trigger trg_res_before_insert:
INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time)
VALUES (@car2_owner, @car2, @slot, @day + INTERVAL 11 HOUR, @day + INTERVAL 13 HOUR);
-- expected: ERROR 1644 (45000): Slot already booked for an overlapping interval

SELECT res_id, slot_id, start_time, end_time, status FROM reservations
WHERE slot_id = @slot AND DATE(start_time) = @day;

-- ---------------------------------------------------------------------
-- SCENARIO 2  COMMIT: full entry -> exit -> payment cycle (atomic procedures)
-- ---------------------------------------------------------------------
SELECT reg_no INTO @walkin FROM vehicles v
WHERE vehicle_type = 'Car'
  AND NOT EXISTS (SELECT 1 FROM entry_logs e LEFT JOIN exit_logs x ON x.entry_id = e.entry_id
                  WHERE e.vehicle_id = v.vehicle_id AND x.exit_id IS NULL)
  AND fn_outstanding_fine(v.vehicle_id) <= 1000
ORDER BY vehicle_id DESC LIMIT 1;

CALL sp_vehicle_entry(@walkin, 2, @entry, @slot_code);
SELECT @walkin AS vehicle, @entry AS entry_id, @slot_code AS allocated_slot;
SELECT slot_code, status FROM parking_slots WHERE slot_code = @slot_code;   -- Occupied (trigger)

CALL sp_vehicle_exit(@walkin, 'UPI', 2, @fee);
SELECT @fee AS fee_charged;
SELECT slot_code, status FROM parking_slots WHERE slot_code = @slot_code;   -- Available (trigger)
SELECT * FROM payments ORDER BY payment_id DESC LIMIT 1;

-- ---------------------------------------------------------------------
-- SCENARIO 3  ROLLBACK: exit whose payment fails must undo the exit too
-- ---------------------------------------------------------------------
CALL sp_vehicle_entry(@walkin, 2, @entry, @slot_code);
SELECT COUNT(*) INTO @exits_before FROM exit_logs;

CALL sp_vehicle_exit(@walkin, 'Bitcoin', 2, @fee);
-- expected: ERROR 1265 Data truncated for column 'method'  (not a valid ENUM value)

SELECT COUNT(*) - @exits_before AS new_exit_rows_should_be_0 FROM exit_logs;
SELECT slot_code, status AS should_still_be_Occupied FROM parking_slots WHERE slot_code = @slot_code;
CALL sp_vehicle_exit(@walkin, 'Cash', 2, @fee);   -- retry with valid method -> succeeds

-- ---------------------------------------------------------------------
-- SCENARIO 4  SAVEPOINT: multi-step manual transaction, undo only the last step
--   Guard records a violation and collects the fine; the fine type was wrong,
--   so roll back to the savepoint (fine undone) but keep the violation record.
-- ---------------------------------------------------------------------
START TRANSACTION;
    INSERT INTO violations (vehicle_id, vtype_id, slot_id, reported_by, violation_time)
    VALUES (@car, 4, @slot, 2, NOW());
    SET @vio = LAST_INSERT_ID();
    SAVEPOINT after_violation;
    INSERT INTO payments (violation_id, amount, method) VALUES (@vio, 300, 'Cash');
    UPDATE violations SET status = 'Paid' WHERE violation_id = @vio;
    SELECT status AS inside_txn FROM violations WHERE violation_id = @vio;      -- Paid
    ROLLBACK TO SAVEPOINT after_violation;
    SELECT status AS after_rollback_to_savepoint FROM violations WHERE violation_id = @vio;  -- Unpaid
COMMIT;
SELECT violation_id, status FROM violations WHERE violation_id = @vio;           -- exists, Unpaid
SELECT COUNT(*) AS payments_for_it_should_be_0 FROM payments WHERE violation_id = @vio;

-- ---------------------------------------------------------------------
-- SCENARIO 5  Business-rule failures (each rolls back cleanly)
-- ---------------------------------------------------------------------
CALL sp_pay_violation(@vio, 'UPI');          -- ok
CALL sp_pay_violation(@vio, 'UPI');          -- ERROR: Violation already settled (no double payment)
CALL sp_vehicle_exit('NOPE0000', 'UPI', 2, @fee);  -- ERROR: Vehicle is not inside
CALL sp_cancel_reservation(@r1, @car2_owner);      -- ERROR: not the owner -> cannot cancel
CALL sp_cancel_reservation(@r1, @car_owner);       -- ok

-- ---------------------------------------------------------------------
-- SCENARIO 6  CURSOR procedure: mark no-shows, then read the audit trail
-- ---------------------------------------------------------------------
-- (value fetched first: the trigger locks parking_slots, so INSERT..SELECT FROM parking_slots is not allowed - error 1442)
SET @d01 = (SELECT slot_id FROM parking_slots WHERE slot_code = 'D-01');
INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time, status)
VALUES (@car_owner, @car, @d01, NOW() - INTERVAL 2 HOUR, NOW() - INTERVAL 1 HOUR, 'Active');
CALL sp_mark_no_shows(@n);
SELECT @n AS reservations_marked_no_show;
SELECT * FROM audit_log ORDER BY log_id DESC LIMIT 10;
