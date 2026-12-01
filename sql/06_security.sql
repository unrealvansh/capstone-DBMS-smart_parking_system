-- =====================================================================
-- Phase 6: Security - RBAC with MySQL 8 roles, least privilege (CO3)
-- Run as root. Procedures use SQL SECURITY DEFINER (MySQL default), so a role
-- only needs EXECUTE on a procedure - it never gets direct write access to the
-- tables the procedure changes.
-- =====================================================================
USE smart_parking;

DROP ROLE IF EXISTS parking_admin, security_staff, parking_user, report_analyst;
CREATE ROLE parking_admin, security_staff, parking_user, report_analyst;

-- Admin: everything on this database (not on other databases, not GRANT OPTION)
GRANT ALL PRIVILEGES ON smart_parking.* TO parking_admin;

-- Security staff (gate): see slots/vehicles, run entry/exit, report violations, issue passes
GRANT SELECT ON smart_parking.parking_slots       TO security_staff;
GRANT SELECT ON smart_parking.parking_zones       TO security_staff;
GRANT SELECT ON smart_parking.vehicles            TO security_staff;
GRANT SELECT ON smart_parking.v_currently_parked  TO security_staff;
GRANT SELECT ON smart_parking.v_current_availability TO security_staff;
GRANT SELECT ON smart_parking.violation_types     TO security_staff;
GRANT INSERT ON smart_parking.violations          TO security_staff;
GRANT SELECT, INSERT ON smart_parking.visitors       TO security_staff;
GRANT SELECT, INSERT ON smart_parking.visitor_passes TO security_staff;
GRANT EXECUTE ON PROCEDURE smart_parking.sp_vehicle_entry TO security_staff;
GRANT EXECUTE ON PROCEDURE smart_parking.sp_vehicle_exit  TO security_staff;

-- Normal user: availability + book/cancel through procedures only
GRANT SELECT ON smart_parking.v_current_availability TO parking_user;
GRANT SELECT ON smart_parking.parking_zones          TO parking_user;
GRANT EXECUTE ON PROCEDURE smart_parking.sp_allocate_slot      TO parking_user;
GRANT EXECUTE ON PROCEDURE smart_parking.sp_reserve_slot       TO parking_user;
GRANT EXECUTE ON PROCEDURE smart_parking.sp_cancel_reservation TO parking_user;

-- Analyst / management: read-only reports, no personal contact data (views hide phone/password)
GRANT SELECT ON smart_parking.v_current_availability TO report_analyst;
GRANT SELECT ON smart_parking.v_zone_utilization_30d TO report_analyst;
GRANT SELECT ON smart_parking.v_unpaid_violations    TO report_analyst;

-- Demo accounts (change passwords before any real deployment)
DROP USER IF EXISTS 'sp_admin'@'localhost', 'gate_guard'@'localhost', 'sp_student'@'localhost',
                    'sp_analyst'@'localhost', 'parking_app'@'localhost';
CREATE USER 'sp_admin'@'localhost'   IDENTIFIED BY 'Admin@123';
CREATE USER 'gate_guard'@'localhost' IDENTIFIED BY 'Guard@123';
CREATE USER 'sp_student'@'localhost' IDENTIFIED BY 'Student@123';
CREATE USER 'sp_analyst'@'localhost' IDENTIFIED BY 'Analyst@123';
GRANT parking_admin  TO 'sp_admin'@'localhost';
GRANT security_staff TO 'gate_guard'@'localhost';
GRANT parking_user   TO 'sp_student'@'localhost';
GRANT report_analyst TO 'sp_analyst'@'localhost';
SET DEFAULT ROLE ALL TO 'sp_admin'@'localhost', 'gate_guard'@'localhost',
                        'sp_student'@'localhost', 'sp_analyst'@'localhost';

-- The Flask web app's own DB account: it can read, run the procedures, and insert only
-- where the app genuinely inserts. It can NOT drop/alter/delete anything.
CREATE USER 'parking_app'@'localhost' IDENTIFIED BY 'App@12345';
GRANT SELECT  ON smart_parking.* TO 'parking_app'@'localhost';
GRANT EXECUTE ON smart_parking.* TO 'parking_app'@'localhost';
GRANT INSERT  ON smart_parking.violations TO 'parking_app'@'localhost';

FLUSH PRIVILEGES;

SHOW GRANTS FOR 'gate_guard'@'localhost' USING security_staff;

-- ---------------------------------------------------------------------
-- RBAC TEST - log in as each user and try these (expected result in comments)
-- ---------------------------------------------------------------------
-- mysql -u gate_guard -pGuard@123 smart_parking
--   SELECT * FROM v_currently_parked;                 -- OK
--   CALL sp_vehicle_entry('<some reg_no>', 2, @e, @s);  -- OK
--   SELECT * FROM users;                              -- ERROR 1142 SELECT command denied
--   DELETE FROM payments;                             -- ERROR 1142 DELETE command denied
--   UPDATE violations SET status = 'Waived';          -- ERROR 1142 UPDATE command denied
--
-- mysql -u sp_student -pStudent@123 smart_parking
--   SELECT * FROM v_current_availability;             -- OK
--   SELECT * FROM reservations;                       -- ERROR 1142 (cannot see others' bookings)
--   CALL sp_vehicle_entry('X', 2, @e, @s);            -- ERROR 1370 execute command denied
--
-- mysql -u sp_analyst -pAnalyst@123 smart_parking
--   SELECT * FROM v_zone_utilization_30d;             -- OK
--   SELECT phone FROM users;                          -- ERROR 1142
