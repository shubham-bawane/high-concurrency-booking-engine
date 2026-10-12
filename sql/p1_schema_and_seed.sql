-- ============================================================================
-- BookMyShow High-Concurrency Ticketing Engine
-- Task P1: Schema Definition & Sample Seed Data
-- Target: MySQL 8.0+ with InnoDB
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 0. Database Setup
-- ----------------------------------------------------------------------------
DROP DATABASE IF EXISTS bookmyshow;
CREATE DATABASE bookmyshow
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

USE bookmyshow;

-- ============================================================================
-- 1. TABLE DEFINITIONS (in FK dependency order)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1.1 THEATRES
-- Represents a physical cinema complex (multiplex).
-- Each theatre has a unique name + city combination.
-- ----------------------------------------------------------------------------
CREATE TABLE theatres (
    theatre_id   INT UNSIGNED    NOT NULL AUTO_INCREMENT,
    name         VARCHAR(120)    NOT NULL,
    city         VARCHAR(60)     NOT NULL,
    address      VARCHAR(255)    NOT NULL,
    total_screens TINYINT UNSIGNED NOT NULL DEFAULT 0,
    created_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,

    PRIMARY KEY (theatre_id),
    UNIQUE KEY uq_theatre_name_city (name, city)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.2 SCREENS
-- A screen (auditorium) belongs to exactly one theatre.
-- screen_number is unique within a theatre.
-- ----------------------------------------------------------------------------
CREATE TABLE screens (
    screen_id      INT UNSIGNED    NOT NULL AUTO_INCREMENT,
    theatre_id     INT UNSIGNED    NOT NULL,
    screen_number  TINYINT UNSIGNED NOT NULL,
    screen_type    ENUM('2D','3D','IMAX','4DX','SCREENX') NOT NULL DEFAULT '2D',
    total_seats    SMALLINT UNSIGNED NOT NULL DEFAULT 0,
    created_at     TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    PRIMARY KEY (screen_id),
    UNIQUE KEY uq_screen_per_theatre (theatre_id, screen_number),
    INDEX idx_screens_theatre (theatre_id),

    CONSTRAINT fk_screens_theatre
        FOREIGN KEY (theatre_id) REFERENCES theatres(theatre_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.3 SEATS
-- Physical seats in a screen. Each seat has a row label (A-Z) and number.
-- The composite (screen_id, row_label, seat_number) is unique.
-- ----------------------------------------------------------------------------
CREATE TABLE seats (
    seat_id      INT UNSIGNED    NOT NULL AUTO_INCREMENT,
    screen_id    INT UNSIGNED    NOT NULL,
    row_label    CHAR(2)         NOT NULL,
    seat_number  SMALLINT UNSIGNED NOT NULL,
    seat_category ENUM('SILVER','GOLD','PLATINUM','RECLINER') NOT NULL DEFAULT 'SILVER',
    price_multiplier DECIMAL(3,2) NOT NULL DEFAULT 1.00,
    created_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    PRIMARY KEY (seat_id),
    UNIQUE KEY uq_seat_position (screen_id, row_label, seat_number),
    INDEX idx_seats_screen (screen_id),

    CONSTRAINT fk_seats_screen
        FOREIGN KEY (screen_id) REFERENCES screens(screen_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.4 MOVIES
-- Master table for movie metadata. Independent entity (no FK deps).
-- ----------------------------------------------------------------------------
CREATE TABLE movies (
    movie_id       INT UNSIGNED    NOT NULL AUTO_INCREMENT,
    title          VARCHAR(200)    NOT NULL,
    language       VARCHAR(30)     NOT NULL DEFAULT 'Hindi',
    genre          VARCHAR(100)    NOT NULL,
    duration_mins  SMALLINT UNSIGNED NOT NULL,
    certification  ENUM('U','UA','A','S') NOT NULL DEFAULT 'UA',
    release_date   DATE            NOT NULL,
    poster_url     VARCHAR(500)    NULL,
    created_at     TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    PRIMARY KEY (movie_id),
    INDEX idx_movies_title (title),
    INDEX idx_movies_release (release_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.5 SHOWS (Showtimes)
-- A show is a specific screening of a movie on a screen at a date+time.
-- UNIQUE constraint prevents double-scheduling a screen at the same slot.
-- Composite index on (screen_id, show_date, start_time) powers P2 queries.
-- ----------------------------------------------------------------------------
CREATE TABLE shows (
    show_id      INT UNSIGNED    NOT NULL AUTO_INCREMENT,
    movie_id     INT UNSIGNED    NOT NULL,
    screen_id    INT UNSIGNED    NOT NULL,
    show_date    DATE            NOT NULL,
    start_time   TIME            NOT NULL,
    end_time     TIME            NOT NULL,
    base_price   DECIMAL(8,2)   NOT NULL DEFAULT 0.00,
    format       ENUM('2D','3D','IMAX','4DX') NOT NULL DEFAULT '2D',
    language     VARCHAR(30)    NOT NULL DEFAULT 'Hindi',
    created_at   TIMESTAMP      NOT NULL DEFAULT CURRENT_TIMESTAMP,

    PRIMARY KEY (show_id),
    UNIQUE KEY uq_screen_slot (screen_id, show_date, start_time),
    INDEX idx_shows_screen_date (screen_id, show_date, start_time),
    INDEX idx_shows_movie (movie_id),
    INDEX idx_shows_date (show_date),

    CONSTRAINT fk_shows_movie
        FOREIGN KEY (movie_id) REFERENCES movies(movie_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT fk_shows_screen
        FOREIGN KEY (screen_id) REFERENCES screens(screen_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.6 USERS
-- Registered platform users. Email is unique.
-- ----------------------------------------------------------------------------
CREATE TABLE users (
    user_id      INT UNSIGNED    NOT NULL AUTO_INCREMENT,
    full_name    VARCHAR(100)    NOT NULL,
    email        VARCHAR(150)    NOT NULL,
    phone        VARCHAR(15)     NULL,
    password_hash VARCHAR(255)   NOT NULL,
    created_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,

    PRIMARY KEY (user_id),
    UNIQUE KEY uq_users_email (email),
    INDEX idx_users_phone (phone)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.7 BOOKINGS
-- A booking groups one or more seats for a user+show.
-- Status tracks the booking lifecycle.
-- ----------------------------------------------------------------------------
CREATE TABLE bookings (
    booking_id    BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    user_id       INT UNSIGNED    NOT NULL,
    show_id       INT UNSIGNED    NOT NULL,
    num_seats     TINYINT UNSIGNED NOT NULL DEFAULT 1,
    total_amount  DECIMAL(10,2)   NOT NULL DEFAULT 0.00,
    status        ENUM('PENDING','CONFIRMED','CANCELLED','EXPIRED') NOT NULL DEFAULT 'PENDING',
    booked_at     TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at    TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,

    PRIMARY KEY (booking_id),
    INDEX idx_bookings_user (user_id),
    INDEX idx_bookings_show (show_id),
    INDEX idx_bookings_status (status),

    CONSTRAINT fk_bookings_user
        FOREIGN KEY (user_id) REFERENCES users(user_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT fk_bookings_show
        FOREIGN KEY (show_id) REFERENCES shows(show_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.8 SHOW_SEATS
-- Per-show instance of each physical seat. This is the HOT TABLE for
-- concurrency control. Supports:
--   • Optimistic locking via `version` column
--   • Pessimistic locking via SELECT ... FOR UPDATE
--   • Lazy hold expiration via `locked_until` timestamp
-- UNIQUE(show_id, seat_id) prevents duplicate seat entries per show.
-- ----------------------------------------------------------------------------
CREATE TABLE show_seats (
    show_seat_id   BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    show_id        INT UNSIGNED    NOT NULL,
    seat_id        INT UNSIGNED    NOT NULL,
    booking_id     BIGINT UNSIGNED NULL      DEFAULT NULL,
    status         ENUM('AVAILABLE','HELD','BOOKED') NOT NULL DEFAULT 'AVAILABLE',
    locked_until   TIMESTAMP       NULL      DEFAULT NULL,
    locked_by      INT UNSIGNED    NULL      DEFAULT NULL,
    version        INT UNSIGNED    NOT NULL  DEFAULT 1,
    updated_at     TIMESTAMP       NOT NULL  DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,

    PRIMARY KEY (show_seat_id),
    UNIQUE KEY uq_show_seat (show_id, seat_id),
    INDEX idx_show_seats_show_status (show_id, status),
    INDEX idx_show_seats_booking (booking_id),
    INDEX idx_show_seats_held_expiry (status, locked_until),

    CONSTRAINT fk_show_seats_show
        FOREIGN KEY (show_id) REFERENCES shows(show_id)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_show_seats_seat
        FOREIGN KEY (seat_id) REFERENCES seats(seat_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT fk_show_seats_booking
        FOREIGN KEY (booking_id) REFERENCES bookings(booking_id)
        ON UPDATE CASCADE ON DELETE SET NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- 1.9 PAYMENTS
-- Records payment attempts. `idempotency_key` ensures webhook retries are
-- safely deduplicated via ON DUPLICATE KEY UPDATE.
-- ----------------------------------------------------------------------------
CREATE TABLE payments (
    payment_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    booking_id      BIGINT UNSIGNED NOT NULL,
    idempotency_key VARCHAR(64)     NOT NULL,
    gateway         ENUM('RAZORPAY','STRIPE','PAYTM','UPI') NOT NULL DEFAULT 'RAZORPAY',
    gateway_txn_id  VARCHAR(100)    NULL,
    amount          DECIMAL(10,2)   NOT NULL,
    currency        CHAR(3)         NOT NULL DEFAULT 'INR',
    status          ENUM('INITIATED','SUCCESS','FAILED','REFUNDED') NOT NULL DEFAULT 'INITIATED',
    paid_at         TIMESTAMP       NULL DEFAULT NULL,
    created_at      TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,

    PRIMARY KEY (payment_id),
    UNIQUE KEY uq_idempotency (idempotency_key),
    INDEX idx_payments_booking (booking_id),
    INDEX idx_payments_gateway_txn (gateway_txn_id),
    INDEX idx_payments_status (status),

    CONSTRAINT fk_payments_booking
        FOREIGN KEY (booking_id) REFERENCES bookings(booking_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;


-- ============================================================================
-- 2. SAMPLE SEED DATA
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 2.1 Theatres (2 multiplexes)
-- ----------------------------------------------------------------------------
INSERT INTO theatres (theatre_id, name, city, address, total_screens) VALUES
(1, 'PVR Phoenix Mall',    'Mumbai',    'Lower Parel, Mumbai 400013',    3),
(2, 'INOX Insignia',       'Bangalore', 'Garuda Mall, Magrath Rd, Bangalore 560025', 2);

-- ----------------------------------------------------------------------------
-- 2.2 Screens (3 screens across 2 theatres)
-- ----------------------------------------------------------------------------
INSERT INTO screens (screen_id, theatre_id, screen_number, screen_type, total_seats) VALUES
(1, 1, 1, '2D',   4),   -- PVR Screen 1 (small for demo: 4 seats)
(2, 1, 2, 'IMAX', 4),   -- PVR Screen 2 (IMAX, 4 seats)
(3, 2, 1, '3D',   4);   -- INOX Screen 1 (3D, 4 seats)

-- ----------------------------------------------------------------------------
-- 2.3 Seats (12 physical seats: 4 per screen, rows A-B × seats 1-2)
-- ----------------------------------------------------------------------------
INSERT INTO seats (seat_id, screen_id, row_label, seat_number, seat_category, price_multiplier) VALUES
-- Screen 1 (PVR 2D)
( 1, 1, 'A', 1, 'SILVER',   1.00),
( 2, 1, 'A', 2, 'SILVER',   1.00),
( 3, 1, 'B', 1, 'GOLD',     1.50),
( 4, 1, 'B', 2, 'GOLD',     1.50),
-- Screen 2 (PVR IMAX)
( 5, 2, 'A', 1, 'GOLD',     1.50),
( 6, 2, 'A', 2, 'GOLD',     1.50),
( 7, 2, 'B', 1, 'PLATINUM', 2.00),
( 8, 2, 'B', 2, 'PLATINUM', 2.00),
-- Screen 3 (INOX 3D)
( 9, 3, 'A', 1, 'SILVER',   1.00),
(10, 3, 'A', 2, 'SILVER',   1.00),
(11, 3, 'B', 1, 'RECLINER', 2.50),
(12, 3, 'B', 2, 'RECLINER', 2.50);

-- ----------------------------------------------------------------------------
-- 2.4 Movies (3 movies)
-- ----------------------------------------------------------------------------
INSERT INTO movies (movie_id, title, language, genre, duration_mins, certification, release_date) VALUES
(1, 'Pushpa 3: The Rampage', 'Telugu', 'Action, Drama',    165, 'UA', '2026-10-10'),
(2, 'Jawan 2',               'Hindi',  'Action, Thriller', 150, 'UA', '2026-10-08'),
(3, 'Stree 3',               'Hindi',  'Horror, Comedy',   140, 'UA', '2026-10-12');

-- ----------------------------------------------------------------------------
-- 2.5 Shows (7-day window: 2026-10-12 through 2026-10-18)
--     Multiple shows per screen per day for realistic scheduling
-- ----------------------------------------------------------------------------
INSERT INTO shows (show_id, movie_id, screen_id, show_date, start_time, end_time, base_price, format, language) VALUES
-- Day 1: 2026-10-12 (Today)
( 1, 1, 1, '2026-10-12', '09:00:00', '11:45:00', 200.00, '2D',   'Telugu'),
( 2, 2, 1, '2026-10-12', '13:00:00', '15:30:00', 220.00, '2D',   'Hindi'),
( 3, 3, 2, '2026-10-12', '10:00:00', '12:20:00', 350.00, 'IMAX', 'Hindi'),
( 4, 1, 3, '2026-10-12', '11:00:00', '13:45:00', 280.00, '3D',   'Telugu'),

-- Day 2: 2026-10-13
( 5, 2, 1, '2026-10-13', '09:30:00', '12:00:00', 200.00, '2D',   'Hindi'),
( 6, 3, 1, '2026-10-13', '14:00:00', '16:20:00', 220.00, '2D',   'Hindi'),
( 7, 1, 2, '2026-10-13', '10:00:00', '12:45:00', 380.00, 'IMAX', 'Telugu'),
( 8, 2, 3, '2026-10-13', '12:00:00', '14:30:00', 280.00, '3D',   'Hindi'),

-- Day 3: 2026-10-14
( 9, 1, 1, '2026-10-14', '10:00:00', '12:45:00', 200.00, '2D',   'Telugu'),
(10, 3, 2, '2026-10-14', '13:00:00', '15:20:00', 350.00, 'IMAX', 'Hindi'),
(11, 2, 3, '2026-10-14', '09:00:00', '11:30:00', 250.00, '3D',   'Hindi'),

-- Day 4: 2026-10-15
(12, 2, 1, '2026-10-15', '11:00:00', '13:30:00', 220.00, '2D',   'Hindi'),
(13, 1, 2, '2026-10-15', '14:00:00', '16:45:00', 380.00, 'IMAX', 'Telugu'),
(14, 3, 3, '2026-10-15', '10:00:00', '12:20:00', 250.00, '3D',   'Hindi'),

-- Day 5: 2026-10-16
(15, 3, 1, '2026-10-16', '09:00:00', '11:20:00', 200.00, '2D',   'Hindi'),
(16, 1, 2, '2026-10-16', '12:00:00', '14:45:00', 380.00, 'IMAX', 'Telugu'),
(17, 2, 3, '2026-10-16', '15:00:00', '17:30:00', 280.00, '3D',   'Hindi'),

-- Day 6: 2026-10-17
(18, 1, 1, '2026-10-17', '10:30:00', '13:15:00', 220.00, '2D',   'Telugu'),
(19, 2, 2, '2026-10-17', '09:00:00', '11:30:00', 350.00, 'IMAX', 'Hindi'),
(20, 3, 3, '2026-10-17', '13:00:00', '15:20:00', 250.00, '3D',   'Hindi'),

-- Day 7: 2026-10-18
(21, 3, 1, '2026-10-18', '11:00:00', '13:20:00', 200.00, '2D',   'Hindi'),
(22, 1, 2, '2026-10-18', '14:00:00', '16:45:00', 380.00, 'IMAX', 'Telugu'),
(23, 2, 3, '2026-10-18', '09:30:00', '12:00:00', 280.00, '3D',   'Hindi');

-- ----------------------------------------------------------------------------
-- 2.6 Users (5 sample users)
-- ----------------------------------------------------------------------------
INSERT INTO users (user_id, full_name, email, phone, password_hash) VALUES
(1, 'Arjun Kapoor',   'arjun@example.com',   '+919876543210', SHA2('password123', 256)),
(2, 'Priya Sharma',   'priya@example.com',   '+919876543211', SHA2('password456', 256)),
(3, 'Rahul Mehta',    'rahul@example.com',    '+919876543212', SHA2('password789', 256)),
(4, 'Sneha Reddy',    'sneha@example.com',    '+919876543213', SHA2('passwordabc', 256)),
(5, 'Vikram Desai',   'vikram@example.com',   '+919876543214', SHA2('passworddef', 256));

-- ----------------------------------------------------------------------------
-- 2.7 Bookings (3 sample bookings in various states)
-- ----------------------------------------------------------------------------
INSERT INTO bookings (booking_id, user_id, show_id, num_seats, total_amount, status) VALUES
(1, 1, 1, 2, 500.00,  'CONFIRMED'),   -- Arjun booked 2 seats for Show 1
(2, 2, 3, 1, 700.00,  'CONFIRMED'),   -- Priya booked 1 IMAX seat for Show 3
(3, 3, 1, 1, 300.00,  'PENDING');      -- Rahul has a pending booking for Show 1

-- ----------------------------------------------------------------------------
-- 2.8 Show Seats
-- Populate show_seats for ALL shows × ALL seats for that screen.
-- This is the hot table that drives concurrency control.
-- We only alter the status for seats that have been booked/held above.
-- ----------------------------------------------------------------------------

-- Helper: Generate show_seats for every (show, seat) combination
-- Show 1 runs on Screen 1 (seats 1-4)
INSERT INTO show_seats (show_id, seat_id, booking_id, status, version) VALUES
(1, 1, 1,    'BOOKED',    2),   -- A1 booked by Arjun (booking 1)
(1, 2, 1,    'BOOKED',    2),   -- A2 booked by Arjun (booking 1)
(1, 3, 3,    'HELD',      2),   -- B1 held by Rahul (booking 3, pending)
(1, 4, NULL, 'AVAILABLE', 1);   -- B2 still available

-- Show 2 runs on Screen 1 (seats 1-4) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(2, 1, 'AVAILABLE', 1),
(2, 2, 'AVAILABLE', 1),
(2, 3, 'AVAILABLE', 1),
(2, 4, 'AVAILABLE', 1);

-- Show 3 runs on Screen 2 (seats 5-8)
INSERT INTO show_seats (show_id, seat_id, booking_id, status, version) VALUES
(3, 5, 2,    'BOOKED',    2),   -- A1 booked by Priya (booking 2)
(3, 6, NULL, 'AVAILABLE', 1),
(3, 7, NULL, 'AVAILABLE', 1),
(3, 8, NULL, 'AVAILABLE', 1);

-- Show 4 runs on Screen 3 (seats 9-12) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(4,  9, 'AVAILABLE', 1),
(4, 10, 'AVAILABLE', 1),
(4, 11, 'AVAILABLE', 1),
(4, 12, 'AVAILABLE', 1);

-- Shows 5-8 (Day 2) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(5, 1, 'AVAILABLE', 1), (5, 2, 'AVAILABLE', 1), (5, 3, 'AVAILABLE', 1), (5, 4, 'AVAILABLE', 1),
(6, 1, 'AVAILABLE', 1), (6, 2, 'AVAILABLE', 1), (6, 3, 'AVAILABLE', 1), (6, 4, 'AVAILABLE', 1),
(7, 5, 'AVAILABLE', 1), (7, 6, 'AVAILABLE', 1), (7, 7, 'AVAILABLE', 1), (7, 8, 'AVAILABLE', 1),
(8, 9, 'AVAILABLE', 1), (8,10, 'AVAILABLE', 1), (8,11, 'AVAILABLE', 1), (8,12, 'AVAILABLE', 1);

-- Shows 9-11 (Day 3) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
( 9, 1, 'AVAILABLE', 1), ( 9, 2, 'AVAILABLE', 1), ( 9, 3, 'AVAILABLE', 1), ( 9, 4, 'AVAILABLE', 1),
(10, 5, 'AVAILABLE', 1), (10, 6, 'AVAILABLE', 1), (10, 7, 'AVAILABLE', 1), (10, 8, 'AVAILABLE', 1),
(11, 9, 'AVAILABLE', 1), (11,10, 'AVAILABLE', 1), (11,11, 'AVAILABLE', 1), (11,12, 'AVAILABLE', 1);

-- Shows 12-14 (Day 4) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(12, 1, 'AVAILABLE', 1), (12, 2, 'AVAILABLE', 1), (12, 3, 'AVAILABLE', 1), (12, 4, 'AVAILABLE', 1),
(13, 5, 'AVAILABLE', 1), (13, 6, 'AVAILABLE', 1), (13, 7, 'AVAILABLE', 1), (13, 8, 'AVAILABLE', 1),
(14, 9, 'AVAILABLE', 1), (14,10, 'AVAILABLE', 1), (14,11, 'AVAILABLE', 1), (14,12, 'AVAILABLE', 1);

-- Shows 15-17 (Day 5) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(15, 1, 'AVAILABLE', 1), (15, 2, 'AVAILABLE', 1), (15, 3, 'AVAILABLE', 1), (15, 4, 'AVAILABLE', 1),
(16, 5, 'AVAILABLE', 1), (16, 6, 'AVAILABLE', 1), (16, 7, 'AVAILABLE', 1), (16, 8, 'AVAILABLE', 1),
(17, 9, 'AVAILABLE', 1), (17,10, 'AVAILABLE', 1), (17,11, 'AVAILABLE', 1), (17,12, 'AVAILABLE', 1);

-- Shows 18-20 (Day 6) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(18, 1, 'AVAILABLE', 1), (18, 2, 'AVAILABLE', 1), (18, 3, 'AVAILABLE', 1), (18, 4, 'AVAILABLE', 1),
(19, 5, 'AVAILABLE', 1), (19, 6, 'AVAILABLE', 1), (19, 7, 'AVAILABLE', 1), (19, 8, 'AVAILABLE', 1),
(20, 9, 'AVAILABLE', 1), (20,10, 'AVAILABLE', 1), (20,11, 'AVAILABLE', 1), (20,12, 'AVAILABLE', 1);

-- Shows 21-23 (Day 7) – all available
INSERT INTO show_seats (show_id, seat_id, status, version) VALUES
(21, 1, 'AVAILABLE', 1), (21, 2, 'AVAILABLE', 1), (21, 3, 'AVAILABLE', 1), (21, 4, 'AVAILABLE', 1),
(22, 5, 'AVAILABLE', 1), (22, 6, 'AVAILABLE', 1), (22, 7, 'AVAILABLE', 1), (22, 8, 'AVAILABLE', 1),
(23, 9, 'AVAILABLE', 1), (23,10, 'AVAILABLE', 1), (23,11, 'AVAILABLE', 1), (23,12, 'AVAILABLE', 1);

-- Set locked_until for the HELD seat (Show 1, Seat B1, Booking 3)
UPDATE show_seats
   SET locked_until = DATE_ADD(NOW(), INTERVAL 10 MINUTE),
       locked_by = 3
 WHERE show_id = 1 AND seat_id = 3;

-- ----------------------------------------------------------------------------
-- 2.9 Payments (2 completed, 1 pending)
-- ----------------------------------------------------------------------------
INSERT INTO payments (payment_id, booking_id, idempotency_key, gateway, gateway_txn_id, amount, currency, status, paid_at) VALUES
(1, 1, 'idem_booking1_v1', 'RAZORPAY', 'pay_RPay_ABC123', 500.00, 'INR', 'SUCCESS', '2026-10-12 09:05:00'),
(2, 2, 'idem_booking2_v1', 'STRIPE',   'pi_Stripe_XYZ789', 700.00, 'INR', 'SUCCESS', '2026-10-12 10:02:00'),
(3, 3, 'idem_booking3_v1', 'UPI',       NULL,               300.00, 'INR', 'INITIATED', NULL);


-- ============================================================================
-- 3. VERIFICATION QUERIES (quick sanity checks)
-- ============================================================================

-- 3.1 Count rows in each table
SELECT 'theatres'   AS tbl, COUNT(*) AS cnt FROM theatres
UNION ALL SELECT 'screens',    COUNT(*) FROM screens
UNION ALL SELECT 'seats',      COUNT(*) FROM seats
UNION ALL SELECT 'movies',     COUNT(*) FROM movies
UNION ALL SELECT 'shows',      COUNT(*) FROM shows
UNION ALL SELECT 'users',      COUNT(*) FROM users
UNION ALL SELECT 'bookings',   COUNT(*) FROM bookings
UNION ALL SELECT 'show_seats', COUNT(*) FROM show_seats
UNION ALL SELECT 'payments',   COUNT(*) FROM payments;

-- 3.2 Verify FK integrity: every show_seat references a valid show and seat
SELECT ss.show_seat_id, ss.show_id, ss.seat_id
  FROM show_seats ss
  LEFT JOIN shows sh ON ss.show_id = sh.show_id
  LEFT JOIN seats se ON ss.seat_id = se.seat_id
 WHERE sh.show_id IS NULL OR se.seat_id IS NULL;
-- Expected: 0 rows (no orphans)

SELECT '✅ P1 Schema & Seed Data loaded successfully.' AS result;
