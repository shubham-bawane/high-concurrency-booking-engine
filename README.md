# BookMyShow High-Concurrency Ticketing Engine

> A production-grade MySQL 8.0 database architecture for a BookMyShow-scale movie ticketing platform, featuring BCNF-normalized schema design, optimistic/pessimistic concurrency control, and idempotent payment webhook processing.

---

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [Entity-Relationship Model](#entity-relationship-model)
- [Table Definitions and Attributes](#table-definitions-and-attributes)
- [Sample Data](#sample-data)
- [Normalization Analysis (1NF to BCNF)](#normalization-analysis-1nf-to-bcnf)
- [Concurrency Control Architecture](#concurrency-control-architecture)
- [Idempotent Payment Webhooks](#idempotent-payment-webhooks)
- [Query Design (Task P2)](#query-design-task-p2)
- [How to Run](#how-to-run)
- [Load Testing](#load-testing)
- [Repository Structure](#repository-structure)
- [License](#license)

---

## Architecture Overview

```
+---------------------------------------------------------------------+
|                            CLIENT LAYER                             |
|       Mobile App   <->   API Gateway   <->   CDN (Static Assets)    |
+----------------------------------+----------------------------------+
                                   |
+----------------------------------v----------------------------------+
|                         APPLICATION LAYER                           |
|  +--------------+       +--------------+     +-------------------+  |
|  | Booking API  |       | Showtime API |     |  Payment Webhook  |  |
|  | (Fastify/Go) |       | (Read-only)  |     | Receiver (UPSERT) |  |
|  +------+-------+       +-------+------+     +---------+---------+  |
|         |                       |                      |            |
|  +------v-----------------------v----------------------v---------+  |
|  |                      CONCURRENCY LAYER                        |  |
|  |  +---------------+   +------------------+   +---------------+ |  |
|  |  | Redis         |   | Optimistic Lock  |   |  Pessimistic  | |  |
|  |  | SET NX EX     |   | (CAS version)    |   |     Lock      | |  |
|  |  | (Dist Lock)   |   | (Low contention) |   | (FOR UPDATE)  | |  |
|  |  +---------------+   +------------------+   +---------------+ |  |
|  +---------------------------------------------------------------+  |
+----------------------------------+----------------------------------+
                                   |
+----------------------------------v----------------------------------+
|                            DATA LAYER                               |
|  +---------------------------------------------------------------+  |
|  |                      MySQL 8.0 (InnoDB)                       |  |
|  |  +----------+ +---------+ +-------+ +--------+ +-----------+  |  |
|  |  | theatres | | screens | | seats | | movies | |   shows   |  |  |
|  |  +----------+ +---------+ +-------+ +--------+ +-----------+  |  |
|  |  +----------+ +----------+ +------------+ +--------------+   |  |
|  |  |  users   | | bookings | | show_seats | |   payments   |   |  |
|  |  +----------+ +----------+ |(HOT TABLE) | | (idempotent) |   |  |
|  |                            +------------+ +--------------+   |  |
|  +---------------------------------------------------------------+  |
+---------------------------------------------------------------------+
```

---

## Entity-Relationship Model

```
+------------+       +------------+       +------------+
|  THEATRES  | 1---M |  SCREENS   | 1---M |   SEATS    |
|            |       |            |       |            |
| theatre_id |       | screen_id  |       | seat_id    |
| name       |       | theatre_id |       | screen_id  |
| city       |       | screen_no  |       | row_label  |
| address    |       | screen_type|       | seat_number|
| total_scr. |       | total_seats|       | category   |
+------------+       +-----+------+       +-----+------+
                           |                     |
                     +-----v------+               |
+------------+ M---1 |   SHOWS    |               |
|   MOVIES   |       |            |               |
|            |       | show_id    |               |
| movie_id   |       | movie_id   |               |
| title      |       | screen_id  |               |
| language   |       | show_date  |               |
| genre      |       | start_time |               |
| duration   |       | end_time   |               |
| cert.      |       | base_price |               |
+------------+       +-----+------+               |
                           |                      |
                     +-----v----------------------v--+
                     |          SHOW_SEATS           |
                     |    (Concurrency Hot Table)    |
                     |                               |
                     | show_seat_id (PK)             |
                     | show_id (FK -> shows)         |
                     | seat_id (FK -> seats)         |
                     | booking_id (FK -> bookings)   |
                     | status (AVAILABLE|HELD|BOOKED)|
                     | locked_until (hold expiry)    |
                     | locked_by (user holding)      |
                     | version (CAS counter)         |
                     | UNIQUE(show_id, seat_id)      |
                     +-------------+-----------------+
                                   |
+------------+       +-------------v+     +------------+
|   USERS    | 1---M |   BOOKINGS   | 1-M |  PAYMENTS  |
|            |       |              |     |            |
| user_id    |       | booking_id   |     | payment_id |
| full_name  |       | user_id      |     | booking_id |
| email      |       | show_id      |     | idemp_key  |
| phone      |       | num_seats    |     | gateway    |
| pass_hash  |       | total_amount |     | txn_id     |
+------------+       | status       |     | amount     |
                     +--------------+     | status     |
                                          +------------+
```

### Relationships Summary

| Relationship | Cardinality | Description |
|---|---|---|
| Theatre -> Screens | 1:M | A multiplex has multiple auditoriums |
| Screen -> Seats | 1:M | Each screen has a fixed seat layout |
| Screen -> Shows | 1:M | Each screen runs multiple shows daily |
| Movie -> Shows | 1:M | A movie plays across multiple shows |
| Show + Seat -> ShowSeat | M:N (junction) | Per-show materialization of each physical seat |
| User -> Bookings | 1:M | A user can make multiple bookings |
| Booking -> ShowSeats | 1:M | A booking reserves one or more seats |
| Booking -> Payments | 1:M | A booking may have multiple payment attempts |

---

## Table Definitions and Attributes

### 1. `theatres` - Cinema Complexes

| Column | Type | Constraints | Description |
|---|---|---|---|
| `theatre_id` | INT UNSIGNED | PK, AUTO_INCREMENT | Unique theatre identifier |
| `name` | VARCHAR(120) | NOT NULL | Multiplex name (e.g., "PVR Phoenix Mall") |
| `city` | VARCHAR(60) | NOT NULL | City location |
| `address` | VARCHAR(255) | NOT NULL | Full street address |
| `total_screens` | TINYINT UNSIGNED | NOT NULL, DEFAULT 0 | Number of screens |
| `created_at` | TIMESTAMP | DEFAULT CURRENT_TIMESTAMP | Record creation time |
| `updated_at` | TIMESTAMP | ON UPDATE CURRENT_TIMESTAMP | Last modification time |

**Indexes:** `UNIQUE(name, city)` - Prevents duplicate theatre entries per city.

---

### 2. `screens` - Auditoriums Within a Theatre

| Column | Type | Constraints | Description |
|---|---|---|---|
| `screen_id` | INT UNSIGNED | PK, AUTO_INCREMENT | Unique screen identifier |
| `theatre_id` | INT UNSIGNED | FK -> theatres, NOT NULL | Parent theatre |
| `screen_number` | TINYINT UNSIGNED | NOT NULL | Screen number within theatre |
| `screen_type` | ENUM('2D','3D','IMAX','4DX','SCREENX') | DEFAULT '2D' | Technology type |
| `total_seats` | SMALLINT UNSIGNED | DEFAULT 0 | Seat capacity |
| `created_at` | TIMESTAMP | DEFAULT CURRENT_TIMESTAMP | Record creation time |

**Indexes:** `UNIQUE(theatre_id, screen_number)`, `idx_screens_theatre(theatre_id)`

---

### 3. `seats` - Physical Seats in a Screen

| Column | Type | Constraints | Description |
|---|---|---|---|
| `seat_id` | INT UNSIGNED | PK, AUTO_INCREMENT | Unique seat identifier |
| `screen_id` | INT UNSIGNED | FK -> screens, NOT NULL | Parent screen |
| `row_label` | CHAR(2) | NOT NULL | Row letter (A, B, ..., Z) |
| `seat_number` | SMALLINT UNSIGNED | NOT NULL | Seat number within row |
| `seat_category` | ENUM('SILVER','GOLD','PLATINUM','RECLINER') | DEFAULT 'SILVER' | Pricing tier |
| `price_multiplier` | DECIMAL(3,2) | DEFAULT 1.00 | Price multiplier for category |

**Indexes:** `UNIQUE(screen_id, row_label, seat_number)` - Prevents duplicate seat positions.

---

### 4. `movies` - Film Catalog

| Column | Type | Constraints | Description |
|---|---|---|---|
| `movie_id` | INT UNSIGNED | PK, AUTO_INCREMENT | Unique movie identifier |
| `title` | VARCHAR(200) | NOT NULL | Movie title |
| `language` | VARCHAR(30) | DEFAULT 'Hindi' | Primary language |
| `genre` | VARCHAR(100) | NOT NULL | Genre classification |
| `duration_mins` | SMALLINT UNSIGNED | NOT NULL | Runtime in minutes |
| `certification` | ENUM('U','UA','A','S') | DEFAULT 'UA' | CBFC rating |
| `release_date` | DATE | NOT NULL | Theatrical release date |
| `poster_url` | VARCHAR(500) | NULLABLE | Poster image URL |

**Indexes:** `idx_movies_title(title)`, `idx_movies_release(release_date)`

---

### 5. `shows` - Individual Screenings

| Column | Type | Constraints | Description |
|---|---|---|---|
| `show_id` | INT UNSIGNED | PK, AUTO_INCREMENT | Unique show identifier |
| `movie_id` | INT UNSIGNED | FK -> movies, NOT NULL | Movie being screened |
| `screen_id` | INT UNSIGNED | FK -> screens, NOT NULL | Screen running the show |
| `show_date` | DATE | NOT NULL | Date of the show |
| `start_time` | TIME | NOT NULL | Show start time |
| `end_time` | TIME | NOT NULL | Show end time |
| `base_price` | DECIMAL(8,2) | DEFAULT 0.00 | Base ticket price |
| `format` | ENUM('2D','3D','IMAX','4DX') | DEFAULT '2D' | Screening format |
| `language` | VARCHAR(30) | DEFAULT 'Hindi' | Show language |

**Indexes:**
- `UNIQUE(screen_id, show_date, start_time)` - Prevents scheduling conflicts
- `idx_shows_screen_date(screen_id, show_date, start_time)` - Covering index for P2 queries
- `idx_shows_movie(movie_id)`, `idx_shows_date(show_date)`

---

### 6. `users` - Registered Users

| Column | Type | Constraints | Description |
|---|---|---|---|
| `user_id` | INT UNSIGNED | PK, AUTO_INCREMENT | Unique user identifier |
| `full_name` | VARCHAR(100) | NOT NULL | Full name |
| `email` | VARCHAR(150) | UNIQUE, NOT NULL | Email address (login) |
| `phone` | VARCHAR(15) | NULLABLE, INDEXED | Phone number |
| `password_hash` | VARCHAR(255) | NOT NULL | SHA-256 hashed password |

---

### 7. `bookings` - Reservation Records

| Column | Type | Constraints | Description |
|---|---|---|---|
| `booking_id` | BIGINT UNSIGNED | PK, AUTO_INCREMENT | Unique booking identifier |
| `user_id` | INT UNSIGNED | FK -> users, NOT NULL | Booking owner |
| `show_id` | INT UNSIGNED | FK -> shows, NOT NULL | Target show |
| `num_seats` | TINYINT UNSIGNED | DEFAULT 1 | Number of seats |
| `total_amount` | DECIMAL(10,2) | DEFAULT 0.00 | Total payment amount |
| `status` | ENUM('PENDING','CONFIRMED','CANCELLED','EXPIRED') | DEFAULT 'PENDING' | Lifecycle state |

---

### 8. `show_seats` - The Concurrency Hot Table

| Column | Type | Constraints | Description |
|---|---|---|---|
| `show_seat_id` | BIGINT UNSIGNED | PK, AUTO_INCREMENT | Unique row identifier |
| `show_id` | INT UNSIGNED | FK -> shows, NOT NULL | Target show |
| `seat_id` | INT UNSIGNED | FK -> seats, NOT NULL | Physical seat reference |
| `booking_id` | BIGINT UNSIGNED | FK -> bookings, NULLABLE | Assigned booking |
| `status` | ENUM('AVAILABLE','HELD','BOOKED') | DEFAULT 'AVAILABLE' | Current seat state |
| `locked_until` | TIMESTAMP | NULLABLE | Hold expiration time |
| `locked_by` | INT UNSIGNED | NULLABLE | User holding the seat |
| `version` | INT UNSIGNED | DEFAULT 1 | Optimistic lock counter |

**Indexes:**
- `UNIQUE(show_id, seat_id)` - One row per seat per show (prevents duplicates)
- `idx_show_seats_show_status(show_id, status)` - Availability lookups
- `idx_show_seats_held_expiry(status, locked_until)` - Expired hold cleanup

---

### 9. `payments` - Payment Records (Idempotent)

| Column | Type | Constraints | Description |
|---|---|---|---|
| `payment_id` | BIGINT UNSIGNED | PK, AUTO_INCREMENT | Unique payment identifier |
| `booking_id` | BIGINT UNSIGNED | FK -> bookings, NOT NULL | Associated booking |
| `idempotency_key` | VARCHAR(64) | UNIQUE, NOT NULL | Webhook dedup key |
| `gateway` | ENUM('RAZORPAY','STRIPE','PAYTM','UPI') | DEFAULT 'RAZORPAY' | Payment gateway |
| `gateway_txn_id` | VARCHAR(100) | NULLABLE, INDEXED | Gateway transaction ID |
| `amount` | DECIMAL(10,2) | NOT NULL | Payment amount |
| `currency` | CHAR(3) | DEFAULT 'INR' | ISO currency code |
| `status` | ENUM('INITIATED','SUCCESS','FAILED','REFUNDED') | DEFAULT 'INITIATED' | Payment state |
| `paid_at` | TIMESTAMP | NULLABLE | Successful payment timestamp |

---

## Sample Data

### Theatres (2 rows)

| theatre_id | name | city | total_screens |
|---|---|---|---|
| 1 | PVR Phoenix Mall | Mumbai | 3 |
| 2 | INOX Insignia | Bangalore | 2 |

### Screens (3 rows)

| screen_id | theatre_id | screen_number | screen_type | total_seats |
|---|---|---|---|---|
| 1 | 1 (PVR) | 1 | 2D | 4 |
| 2 | 1 (PVR) | 2 | IMAX | 4 |
| 3 | 2 (INOX) | 1 | 3D | 4 |

### Seats (12 rows - 4 per screen)

| seat_id | screen_id | row_label | seat_number | category | price_mult |
|---|---|---|---|---|---|
| 1 | 1 | A | 1 | SILVER | 1.00 |
| 2 | 1 | A | 2 | SILVER | 1.00 |
| 3 | 1 | B | 1 | GOLD | 1.50 |
| 4 | 1 | B | 2 | GOLD | 1.50 |
| 5 | 2 | A | 1 | GOLD | 1.50 |
| 6 | 2 | A | 2 | GOLD | 1.50 |
| 7 | 2 | B | 1 | PLATINUM | 2.00 |
| 8 | 2 | B | 2 | PLATINUM | 2.00 |
| 9 | 3 | A | 1 | SILVER | 1.00 |
| 10 | 3 | A | 2 | SILVER | 1.00 |
| 11 | 3 | B | 1 | RECLINER | 2.50 |
| 12 | 3 | B | 2 | RECLINER | 2.50 |

### Movies (3 rows)

| movie_id | title | language | genre | duration | cert | release_date |
|---|---|---|---|---|---|---|
| 1 | Pushpa 3: The Rampage | Telugu | Action, Drama | 165 min | UA | 2026-10-10 |
| 2 | Jawan 2 | Hindi | Action, Thriller | 150 min | UA | 2026-10-08 |
| 3 | Stree 3 | Hindi | Horror, Comedy | 140 min | UA | 2026-10-12 |

### Shows (23 rows across 7 days: 2026-10-12 to 2026-10-18)

| show_id | movie | screen | date | start | end | price | format |
|---|---|---|---|---|---|---|---|
| 1 | Pushpa 3 | PVR Scr 1 | Oct 12 | 09:00 | 11:45 | INR 200 | 2D |
| 2 | Jawan 2 | PVR Scr 1 | Oct 12 | 13:00 | 15:30 | INR 220 | 2D |
| 3 | Stree 3 | PVR Scr 2 | Oct 12 | 10:00 | 12:20 | INR 350 | IMAX |
| 4 | Pushpa 3 | INOX Scr 1 | Oct 12 | 11:00 | 13:45 | INR 280 | 3D |
| ... | *(19 more shows across Days 2 to 7)* | | | | | | |

### Users (5 rows)

| user_id | full_name | email | phone |
|---|---|---|---|
| 1 | Arjun Kapoor | arjun@example.com | +919876543210 |
| 2 | Priya Sharma | priya@example.com | +919876543211 |
| 3 | Rahul Mehta | rahul@example.com | +919876543212 |
| 4 | Sneha Reddy | sneha@example.com | +919876543213 |
| 5 | Vikram Desai | vikram@example.com | +919876543214 |

---

## Normalization Analysis (1NF to BCNF)

### First Normal Form (1NF)

**Requirement:** All attributes contain atomic (indivisible) values; no repeating groups.

| Verification | Evidence |
|---|---|
| Atomic values | Every column stores a single scalar value. No arrays, JSON blobs, or comma-separated lists. `genre` stores a descriptive string (not a set of enums). |
| No repeating groups | Seat information is NOT stored as `seat_1, seat_2, ...` columns in bookings. Instead, the `show_seats` junction table handles the M:N relationship. |
| Primary keys defined | Every table has a single-column surrogate PK (`AUTO_INCREMENT`). |

### Second Normal Form (2NF)

**Requirement:** 1NF + no partial dependencies (every non-key attribute depends on the *entire* primary key).

| Table | PK | Partial Dependency Check |
|---|---|---|
| `theatres` | `theatre_id` | Single-column PK -> no partial dependencies possible |
| `screens` | `screen_id` | Single-column PK -> no partial dependencies possible |
| `seats` | `seat_id` | `row_label`, `seat_number`, `seat_category` all depend on the specific seat, not just the screen |
| `movies` | `movie_id` | Single-column PK -> no partial dependencies possible |
| `shows` | `show_id` | `show_date`, `start_time`, `base_price` all depend on the specific show instance |
| `show_seats` | `show_seat_id` | Status and version depend on the specific show+seat combo. Using surrogate PK avoids composite key partial dependency issues |
| `bookings` | `booking_id` | All attributes depend on the specific booking |
| `payments` | `payment_id` | All attributes depend on the specific payment attempt |

**Key Design Decision:** `show_seats` uses a surrogate PK (`show_seat_id`) instead of a composite PK `(show_id, seat_id)`. This avoids partial dependencies where `status` might depend on only `show_id`. The `UNIQUE(show_id, seat_id)` constraint still enforces the business rule.

### Third Normal Form (3NF)

**Requirement:** 2NF + no transitive dependencies (non-key attributes don't depend on other non-key attributes).

| Potential Concern | Resolution |
|---|---|
| `shows.language` depends on `movies.language`? | **No.** A show can override the movie's language (e.g., dubbed versions). `shows.language` is independently determined by the scheduling decision. |
| `screens.total_seats` derived from `COUNT(seats)`? | This is a **denormalized cache** for performance. The canonical data lives in the `seats` table. Documented as an intentional optimization. |
| `theatres.total_screens` derived from `COUNT(screens)`? | Same pattern - denormalized cache with the source of truth in `screens`. |
| `bookings.total_amount` derived from seat prices? | Stored at booking time to create an immutable financial record. Price changes after booking don't affect existing bookings. |

### Boyce-Codd Normal Form (BCNF)

**Requirement:** 3NF + for every functional dependency `X -> Y`, `X` must be a superkey.

| Table | Functional Dependencies | BCNF Proof |
|---|---|---|
| `theatres` | `{theatre_id} -> all attrs` | `theatre_id` is the PK (superkey) - PASS |
| | `{name, city} -> theatre_id` | `{name, city}` is a candidate key (UNIQUE constraint) - PASS |
| `screens` | `{screen_id} -> all attrs` | `screen_id` is PK - PASS |
| | `{theatre_id, screen_number} -> screen_id` | Candidate key (UNIQUE) - PASS |
| `seats` | `{seat_id} -> all attrs` | `seat_id` is PK - PASS |
| | `{screen_id, row_label, seat_number} -> seat_id` | Candidate key (UNIQUE) - PASS |
| `movies` | `{movie_id} -> all attrs` | PK - PASS |
| `shows` | `{show_id} -> all attrs` | PK - PASS |
| | `{screen_id, show_date, start_time} -> show_id` | Candidate key (UNIQUE) - PASS |
| `users` | `{user_id} -> all attrs` | PK - PASS |
| | `{email} -> user_id` | Candidate key (UNIQUE) - PASS |
| `show_seats` | `{show_seat_id} -> all attrs` | PK - PASS |
| | `{show_id, seat_id} -> show_seat_id` | Candidate key (UNIQUE) - PASS |
| `bookings` | `{booking_id} -> all attrs` | PK - PASS |
| `payments` | `{payment_id} -> all attrs` | PK - PASS |
| | `{idempotency_key} -> payment_id` | Candidate key (UNIQUE) - PASS |

**Conclusion:** Every determinant in every table is a superkey. The schema is in **BCNF** with no anomalies.

---

## Concurrency Control Architecture

### The Problem

When 500 users simultaneously try to book seat A1 for the same show:
- Without locking: Multiple users could read `status = 'AVAILABLE'` and all proceed to book -> **double booking**
- With naive locking: Deadlocks, lost updates, or serialization bottleneck

### Three-Layer Defense

#### Layer 1: Redis Distributed Lock (`SET NX EX`)

```
Redis Key:  seat_lock:{show_id}:{seat_id}
Value:      {user_id}:{uuid}
TTL:        10 seconds

Command:    SET seat_lock:1:1 "user42:abc123" NX EX 10
```

- **NX** - Only set if key does Not eXist (mutex)
- **EX 10** - Auto-expires after 10 seconds (prevents deadlocks)
- Only the lock holder proceeds to MySQL
- 499 of 500 concurrent requests are rejected at Redis layer (< 1ms)

#### Layer 2: Optimistic Locking (CAS via `version` column)

```sql
-- Read current version
SELECT version FROM show_seats WHERE show_id = ? AND seat_id = ?;
-- -> version = 1

-- Compare-And-Swap UPDATE
UPDATE show_seats
   SET status = 'HELD', version = version + 1
 WHERE show_id = ? AND seat_id = ?
   AND version = 1                          -- CAS guard
   AND (status = 'AVAILABLE' OR (status = 'HELD' AND locked_until < NOW()));

-- Check: ROW_COUNT() = 1 -> success, 0 -> conflict (retry or fail)
```

- No lock acquisition needed - uses InnoDB's row-level locking only during UPDATE
- Scales linearly under moderate contention
- Application retries on conflict (or fails fast)

#### Layer 3: Pessimistic Locking (SELECT ... FOR UPDATE)

```sql
START TRANSACTION;

-- Acquire exclusive row-level locks (ORDER BY prevents deadlocks)
SELECT * FROM show_seats
 WHERE show_id = ? AND seat_id IN (1, 2, 3)
 ORDER BY seat_id ASC
 FOR UPDATE;

-- Safe to modify - other transactions will WAIT
UPDATE show_seats SET status = 'BOOKED', booking_id = ? WHERE ...;

COMMIT;
-- Locks released
```

- Used for the final booking confirmation (payment received -> BOOKED)
- `ORDER BY seat_id` prevents deadlocks when locking multiple seats
- Short-lived transactions (< 50ms) minimize lock hold time

### Lazy Hold Expiration

Instead of running a cron job to release expired holds, we check at query time:

```sql
WHERE status = 'AVAILABLE'
   OR (status = 'HELD' AND locked_until < NOW())
```

This treats expired holds as available, eliminating the need for background cleanup.

---

## Idempotent Payment Webhooks

Payment gateways (Razorpay, Stripe) may retry webhook notifications. The `idempotency_key` with `ON DUPLICATE KEY UPDATE` ensures exactly-once processing:

```sql
INSERT INTO payments (booking_id, idempotency_key, gateway, amount, status, paid_at)
VALUES (?, ?, 'RAZORPAY', ?, 'SUCCESS', NOW())
ON DUPLICATE KEY UPDATE
    status = CASE
        WHEN VALUES(status) = 'SUCCESS' AND status IN ('INITIATED','FAILED')
            THEN 'SUCCESS'                    -- Valid transition
        WHEN VALUES(status) = 'REFUNDED' AND status = 'SUCCESS'
            THEN 'REFUNDED'                   -- Valid transition
        ELSE status                           -- Ignore invalid/duplicate
    END,
    gateway_txn_id = COALESCE(VALUES(gateway_txn_id), gateway_txn_id),
    updated_at = NOW();
```

### State Machine

```
INITIATED ---> SUCCESS ---> REFUNDED
    |
    +--------> FAILED ---> SUCCESS (retry)
```

---

## Query Design (Task P2)

### Query 2A: Granular Showtime Listing

Lists every show at a theatre on a given date with real-time seat availability:

```sql
SELECT sh.show_id, m.title, sh.language, sh.format,
       sc.screen_number, sh.start_time, sh.end_time, sh.base_price,
       (SELECT COUNT(*) FROM show_seats ss
         WHERE ss.show_id = sh.show_id
           AND (ss.status = 'AVAILABLE'
                OR (ss.status = 'HELD' AND ss.locked_until < NOW()))) AS avail_seats
FROM shows sh
JOIN screens sc ON sh.screen_id = sc.screen_id
JOIN movies  m  ON sh.movie_id  = m.movie_id
WHERE sc.theatre_id = 1 AND sh.show_date = '2026-10-12'
ORDER BY m.title, sh.start_time;
```

### Query 2B: BookMyShow Mobile View (Aggregated)

Groups shows by movie with comma-separated timings (matches mobile app UI):

```sql
SELECT m.title, CONCAT(sh.language, ' / ', sh.format) AS format_info,
       GROUP_CONCAT(TIME_FORMAT(sh.start_time, '%h:%i %p')
                    ORDER BY sh.start_time SEPARATOR ', ') AS show_timings
FROM shows sh
JOIN screens sc ON sh.screen_id = sc.screen_id
JOIN movies  m  ON sh.movie_id  = m.movie_id
WHERE sc.theatre_id = 1 AND sh.show_date = '2026-10-12'
GROUP BY m.movie_id, sh.language, sh.format
ORDER BY m.title;
```

### Index Coverage

| Query Pattern | Index Used | Type |
|---|---|---|
| `WHERE sc.theatre_id = ?` | `idx_screens_theatre` | ref |
| `WHERE sh.screen_id = ? AND sh.show_date = ?` | `idx_shows_screen_date` | ref (covering) |
| `WHERE ss.show_id = ? AND ss.status = ?` | `idx_show_seats_show_status` | ref |

EXPLAIN analysis confirms **zero full table scans** for all P2 queries.

---

## How to Run

### Prerequisites

- MySQL 8.0+ installed and running
- Or Docker + Docker Compose

### Option 1: Direct MySQL

```bash
# Create schema and seed data
mysql -u root -p < sql/p1_schema_and_seed.sql

# Run showtime queries
mysql -u root -p bookmyshow < sql/p2_showtimes_query.sql

# Run concurrency demos
mysql -u root -p bookmyshow < sql/concurrency_locking_demo.sql
```

### Option 2: Docker Compose

```bash
cd load-test

# Start MySQL 8.0 + Redis 7
docker compose up -d

# Wait for MySQL to initialize (~30 seconds)
docker compose logs -f mysql

# Schema is auto-loaded via docker-entrypoint-initdb.d

# Run P2 queries
docker exec -i bms-mysql mysql -ubms_user -pbms_password bookmyshow < ../sql/p2_showtimes_query.sql
```

---

## Load Testing

### Race Condition Simulator

Fires 200 parallel threads all competing for the exact same seat:

```bash
cd load-test

# Install dependencies
pip install mysql-connector-python redis

# Run with optimistic locking strategy
python simulate_race_condition.py optimistic

# Run with Redis distributed lock strategy
python simulate_race_condition.py redis
```

### Expected Output

```
======================================================================
BookMyShow Race Condition Simulator
Strategy: OPTIMISTIC
======================================================================
  Threads:     200
  Target:      Show 5, Seat 1

Launching 200 concurrent booking attempts...

======================================================================
RACE CONDITION RESULTS
======================================================================
  Successes:     1
  Conflicts:     199
  Errors:        0
  Winner:        Thread-042 (booking #7)

======================================================================
VERIFICATION RESULTS
======================================================================
  Seat status:      BOOKED
  Booking ID:       7
  Booked count:     1

  PASS: Zero double-bookings. Exactly 1 winner.
```

### Configuration

| Variable | Default | Description |
|---|---|---|
| `NUM_THREADS` | 200 | Number of concurrent booking attempts |
| `TARGET_SHOW` | 5 | Show ID to target |
| `TARGET_SEAT` | 1 | Seat ID to target |
| `DB_HOST` | 127.0.0.1 | MySQL host |
| `REDIS_HOST` | 127.0.0.1 | Redis host |

---

## Repository Structure

```
high-concurrency-booking-engine/
|-- README.md                              <- Main project documentation
|-- sql/
|   |-- p1_schema_and_seed.sql             <- Task P1: DDL + 7-day seed data
|   |-- p2_showtimes_query.sql             <- Task P2: Showtime queries + EXPLAIN
|   `-- concurrency_locking_demo.sql       <- Locking and webhook SQL proofs
`-- load-test/
    |-- docker-compose.yml                 <- MySQL 8.0 + Redis 7 stack
    `-- simulate_race_condition.py         <- 200-thread race condition test
```

---

## License

MIT License - Built for educational and interview demonstration purposes.
