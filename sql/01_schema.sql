-- =====================================================================
-- Smart Parking Management & Allocation System  (DBMS Capstone - Project 6)
-- Phase 1: DDL - 14 normalized tables (3NF), keys, CHECK constraints, indexes
-- MySQL 8.0.16+ (CHECK constraints, window functions, CTEs, SKIP LOCKED)
-- =====================================================================
DROP DATABASE IF EXISTS smart_parking;
CREATE DATABASE smart_parking;
USE smart_parking;

-- Who can log in. One row per person; role decides what they may do (RBAC in app + DB).
CREATE TABLE users (
    user_id       INT PRIMARY KEY AUTO_INCREMENT,
    full_name     VARCHAR(80)  NOT NULL,
    email         VARCHAR(100) NOT NULL UNIQUE,
    phone         VARCHAR(15)  NOT NULL UNIQUE,
    user_type     ENUM('Student','Employee','Resident','Security','Admin') NOT NULL,
    password_hash CHAR(64)     NOT NULL,              -- SHA-256 hex
    created_at    DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE vehicles (
    vehicle_id   INT PRIMARY KEY AUTO_INCREMENT,
    reg_no       VARCHAR(15) NOT NULL UNIQUE,          -- candidate key
    owner_id     INT NOT NULL,
    vehicle_type ENUM('Car','Bike','EV') NOT NULL,
    model        VARCHAR(50),
    CONSTRAINT fk_vehicle_owner FOREIGN KEY (owner_id) REFERENCES users(user_id) ON DELETE CASCADE
);

CREATE TABLE parking_zones (
    zone_id     INT PRIMARY KEY AUTO_INCREMENT,
    zone_name   VARCHAR(40) NOT NULL UNIQUE,
    location    VARCHAR(80) NOT NULL,
    hourly_rate DECIMAL(6,2) NOT NULL CHECK (hourly_rate >= 0),
    open_time   TIME NOT NULL DEFAULT '06:00:00',
    close_time  TIME NOT NULL DEFAULT '23:00:00',
    CHECK (close_time > open_time)
);

CREATE TABLE parking_slots (
    slot_id   INT PRIMARY KEY AUTO_INCREMENT,
    zone_id   INT NOT NULL,
    slot_code VARCHAR(10) NOT NULL UNIQUE,             -- e.g. A-01
    slot_type ENUM('Car','Bike','EV') NOT NULL,
    status    ENUM('Available','Occupied','Maintenance') NOT NULL DEFAULT 'Available',
    CONSTRAINT fk_slot_zone FOREIGN KEY (zone_id) REFERENCES parking_zones(zone_id)
);

CREATE TABLE reservations (
    res_id     INT PRIMARY KEY AUTO_INCREMENT,
    user_id    INT NOT NULL,
    vehicle_id INT NOT NULL,
    slot_id    INT NOT NULL,
    start_time DATETIME NOT NULL,
    end_time   DATETIME NOT NULL,
    status     ENUM('Active','Completed','Cancelled','NoShow') NOT NULL DEFAULT 'Active',
    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (end_time > start_time),
    CONSTRAINT fk_res_user    FOREIGN KEY (user_id)    REFERENCES users(user_id),
    CONSTRAINT fk_res_vehicle FOREIGN KEY (vehicle_id) REFERENCES vehicles(vehicle_id),
    CONSTRAINT fk_res_slot    FOREIGN KEY (slot_id)    REFERENCES parking_slots(slot_id)
);

CREATE TABLE entry_logs (
    entry_id   INT PRIMARY KEY AUTO_INCREMENT,
    vehicle_id INT NOT NULL,
    slot_id    INT NOT NULL,
    res_id     INT NULL UNIQUE,                         -- a reservation is used at most once
    entry_time DATETIME NOT NULL,
    gate_staff INT NOT NULL,
    CONSTRAINT fk_entry_vehicle FOREIGN KEY (vehicle_id) REFERENCES vehicles(vehicle_id),
    CONSTRAINT fk_entry_slot    FOREIGN KEY (slot_id)    REFERENCES parking_slots(slot_id),
    CONSTRAINT fk_entry_res     FOREIGN KEY (res_id)     REFERENCES reservations(res_id),
    CONSTRAINT fk_entry_staff   FOREIGN KEY (gate_staff) REFERENCES users(user_id)
);

-- Exit is its own relation (1:1 with entry) so an open visit has no NULL exit columns.
CREATE TABLE exit_logs (
    exit_id   INT PRIMARY KEY AUTO_INCREMENT,
    entry_id  INT NOT NULL UNIQUE,
    exit_time DATETIME NOT NULL,
    fee       DECIMAL(8,2) NOT NULL CHECK (fee >= 0),
    CONSTRAINT fk_exit_entry FOREIGN KEY (entry_id) REFERENCES entry_logs(entry_id)
);

CREATE TABLE visitors (
    visitor_id   INT PRIMARY KEY AUTO_INCREMENT,
    full_name    VARCHAR(80) NOT NULL,
    phone        VARCHAR(15) NOT NULL,
    host_user_id INT NOT NULL,
    CONSTRAINT fk_visitor_host FOREIGN KEY (host_user_id) REFERENCES users(user_id)
);

CREATE TABLE visitor_passes (
    pass_id    INT PRIMARY KEY AUTO_INCREMENT,
    visitor_id INT NOT NULL,
    reg_no     VARCHAR(15) NOT NULL,
    zone_id    INT NOT NULL,
    valid_from DATETIME NOT NULL,
    valid_to   DATETIME NOT NULL,
    issued_by  INT NOT NULL,
    CHECK (valid_to > valid_from),
    CONSTRAINT fk_pass_visitor FOREIGN KEY (visitor_id) REFERENCES visitors(visitor_id),
    CONSTRAINT fk_pass_zone    FOREIGN KEY (zone_id)    REFERENCES parking_zones(zone_id),
    CONSTRAINT fk_pass_issuer  FOREIGN KEY (issued_by)  REFERENCES users(user_id)
);

-- Fine amount lives here, not in violations: removes update anomaly (change fine once).
CREATE TABLE violation_types (
    vtype_id    INT PRIMARY KEY AUTO_INCREMENT,
    vtype_name  VARCHAR(50) NOT NULL UNIQUE,
    fine_amount DECIMAL(8,2) NOT NULL CHECK (fine_amount > 0)
);

CREATE TABLE violations (
    violation_id   INT PRIMARY KEY AUTO_INCREMENT,
    vehicle_id     INT NOT NULL,
    vtype_id       INT NOT NULL,
    slot_id        INT NULL,
    reported_by    INT NOT NULL,
    violation_time DATETIME NOT NULL,
    status         ENUM('Unpaid','Paid','Waived') NOT NULL DEFAULT 'Unpaid',
    CONSTRAINT fk_vio_vehicle  FOREIGN KEY (vehicle_id)  REFERENCES vehicles(vehicle_id),
    CONSTRAINT fk_vio_type     FOREIGN KEY (vtype_id)    REFERENCES violation_types(vtype_id),
    CONSTRAINT fk_vio_slot     FOREIGN KEY (slot_id)     REFERENCES parking_slots(slot_id),
    CONSTRAINT fk_vio_reporter FOREIGN KEY (reported_by) REFERENCES users(user_id)
);

CREATE TABLE payments (
    payment_id   INT PRIMARY KEY AUTO_INCREMENT,
    violation_id INT NULL UNIQUE,
    exit_id      INT NULL UNIQUE,
    amount       DECIMAL(8,2) NOT NULL CHECK (amount > 0),
    method       ENUM('UPI','Card','Cash') NOT NULL,
    paid_at      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    -- exactly one of violation / parking fee
    CHECK ((violation_id IS NULL) <> (exit_id IS NULL)),
    CONSTRAINT fk_pay_violation FOREIGN KEY (violation_id) REFERENCES violations(violation_id),
    CONSTRAINT fk_pay_exit      FOREIGN KEY (exit_id)      REFERENCES exit_logs(exit_id)
);

CREATE TABLE audit_log (
    log_id     INT PRIMARY KEY AUTO_INCREMENT,
    table_name VARCHAR(30) NOT NULL,
    record_id  INT NOT NULL,
    action     VARCHAR(30) NOT NULL,
    details    VARCHAR(255),
    db_user    VARCHAR(100) NOT NULL DEFAULT (CURRENT_USER()),
    logged_at  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- ---------------- Indexes (justified with EXPLAIN in 05_queries.sql) ----------------
-- Overlap check on a slot scans by slot + time window: most frequent query in the system.
CREATE INDEX idx_res_slot_time   ON reservations (slot_id, start_time, end_time);
-- Peak-hour / hourly demand reports filter and group on entry_time.
CREATE INDEX idx_entry_time      ON entry_logs (entry_time);
-- Repeat violator + unpaid lookup.
CREATE INDEX idx_vio_vehicle_st  ON violations (vehicle_id, status);
