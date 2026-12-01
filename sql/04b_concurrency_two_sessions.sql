-- =====================================================================
-- Two-session concurrency demo (MANDATORY CHALLENGE, CO3)
-- Open TWO MySQL connections (two Workbench tabs or two terminals).
-- Run the steps in the order of the numbers, switching windows as indicated.
-- Automated version of the same test: python tests/run_tests.py
-- =====================================================================

/* ------------------------------------------------------------------
   DEMO A - Same slot, overlapping time: the second booking must fail
   ------------------------------------------------------------------ */

-- [1] SESSION A
USE smart_parking;
SET @day = CURDATE() + INTERVAL 5 DAY;
SET @slot = (SELECT slot_id FROM parking_slots WHERE slot_code = 'A-02');
START TRANSACTION;
SELECT * FROM parking_slots WHERE slot_id = @slot FOR UPDATE;    -- A now holds the row lock
INSERT INTO reservations (user_id, vehicle_id, slot_id, start_time, end_time)
SELECT owner_id, vehicle_id, @slot, @day + INTERVAL 10 HOUR, @day + INTERVAL 12 HOUR
FROM vehicles WHERE vehicle_type = 'Car' LIMIT 1;
-- (do NOT commit yet)

-- [2] SESSION B
USE smart_parking;
SET @day = CURDATE() + INTERVAL 5 DAY;
SET @slot = (SELECT slot_id FROM parking_slots WHERE slot_code = 'A-02');
SELECT vehicle_id, owner_id INTO @v, @u FROM vehicles WHERE vehicle_type = 'Car' LIMIT 1 OFFSET 1;
CALL sp_reserve_slot(@u, @v, @slot, @day + INTERVAL 11 HOUR, @day + INTERVAL 13 HOUR, @r);
-- >>> B HANGS here: it is waiting for A's lock on the slot row (show this to the examiner)

-- [3] SESSION A
COMMIT;

-- [4] SESSION B  (returns immediately after A's commit)
-- ERROR 1644 (45000): Slot not available for this interval
-- B re-read the data after getting the lock (READ COMMITTED) and saw A's booking.
-- Without the lock both would have seen "free" and both would have inserted = double allocation.


/* ------------------------------------------------------------------
   DEMO B - Dynamic allocation: two users ask for "any car slot in Zone D"
   at the same moment. SKIP LOCKED gives them DIFFERENT slots, no waiting.
   ------------------------------------------------------------------ */

-- [1] SESSION A
SET @day = CURDATE() + INTERVAL 6 DAY;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
SELECT slot_id, slot_code FROM parking_slots
WHERE zone_id = 4 AND slot_type = 'Car'
  AND fn_slot_is_free(slot_id, @day + INTERVAL 9 HOUR, @day + INTERVAL 11 HOUR) = 1
ORDER BY slot_id LIMIT 1
FOR UPDATE SKIP LOCKED;                       -- gets D-01 and locks it

-- [2] SESSION B   (same query)
SET @day = CURDATE() + INTERVAL 6 DAY;
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
SELECT slot_id, slot_code FROM parking_slots
WHERE zone_id = 4 AND slot_type = 'Car'
  AND fn_slot_is_free(slot_id, @day + INTERVAL 9 HOUR, @day + INTERVAL 11 HOUR) = 1
ORDER BY slot_id LIMIT 1
FOR UPDATE SKIP LOCKED;                       -- skips locked D-01, gets D-02 instantly

-- [3] both sessions
ROLLBACK;   -- (sp_allocate_slot does exactly this and then inserts + commits)


/* ------------------------------------------------------------------
   DEMO C - Lost update on the same fine (two cashiers)
   ------------------------------------------------------------------ */
-- [1] SESSION A:  START TRANSACTION;
--                 SELECT status FROM violations WHERE violation_id = 1 FOR UPDATE;
-- [2] SESSION B:  CALL sp_pay_violation(1, 'UPI');      -- waits for A
-- [3] SESSION A:  UPDATE violations SET status = 'Paid' WHERE violation_id = 1; COMMIT;
-- [4] SESSION B:  ERROR 1644: Violation already settled  (fine is not collected twice)
-- (pick a violation that is 'Unpaid':  SELECT violation_id FROM violations WHERE status='Unpaid' LIMIT 1;)


/* ------------------------------------------------------------------
   DEADLOCK note
   Session A locks slot 1 then slot 2; Session B locks slot 2 then slot 1 -> each waits
   for the other. InnoDB detects the cycle and kills one with
   ERROR 1213 (40001): Deadlock found when trying to get lock; try restarting transaction
   Our procedures avoid this: each one locks only ONE slot row, and multi-row scans
   always go in slot_id order (ORDER BY slot_id), so a lock cycle cannot form.
   Try it:
   [1] A: START TRANSACTION; SELECT * FROM parking_slots WHERE slot_id = 1 FOR UPDATE;
   [2] B: START TRANSACTION; SELECT * FROM parking_slots WHERE slot_id = 2 FOR UPDATE;
   [3] A: SELECT * FROM parking_slots WHERE slot_id = 2 FOR UPDATE;   -- waits
   [4] B: SELECT * FROM parking_slots WHERE slot_id = 1 FOR UPDATE;   -- ERROR 1213 deadlock
   ------------------------------------------------------------------ */
