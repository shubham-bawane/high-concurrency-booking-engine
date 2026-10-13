# Antigravity Agent Execution Plan: BookMyShow High-Concurrency Ticketing Backend & DB Design

## 1. Objective & Scope
Build the complete database architecture, executable MySQL 8.0 scripts, and concurrency verification suite for a BookMyShow-scale movie ticketing platform.

### Primary Graded Deliverables (Must-Have for PR)
1. `README.md` — Documents all entities, attributes, sample data rows, 1NF/2NF/3NF/BCNF normalization proofs, and locking/webhook architecture.
2. `sql/p1_schema_and_seed.sql` — Directly executable MySQL 8.0 script creating all normalized tables, indexes, constraints, and 7-day sample data.
3. `sql/p2_showtimes_query.sql` — Directly executable MySQL 8.0 queries to list all shows and timings at a given theatre on a given date, plus EXPLAIN analysis.

### Secondary Verification Deliverables (Phase 2 — Load Test)
4. `sql/concurrency_locking_demo.sql` — Executable SQL for optimistic locking, pessimistic locking, lazy hold expiration, and idempotent webhook upserts.
5. `load-test/docker-compose.yml` — Spins up MySQL 8.0 + Redis 7 locally.
6. `load-test/simulate_race_condition.py` — 200 parallel threads competing for the exact same seat, proving zero double-bookings.

---

## 2. Target Repository Structure

```text
high-concurrency-booking-engine/
├── README.md                         ✅ Full submission document
├── PLAN.md                           ✅ This execution plan
├── sql/
│   ├── p1_schema_and_seed.sql        ✅ Task P1: MySQL 8.0 DDL + Sample INSERTs
│   ├── p2_showtimes_query.sql        ✅ Task P2: Theatre/Date lookup queries + EXPLAIN
│   └── concurrency_locking_demo.sql  ✅ Optimistic, Pessimistic & Idempotent Webhooks
└── load-test/
    ├── docker-compose.yml            ✅ MySQL 8.0 + Redis 7 stack
    └── simulate_race_condition.py    ✅ 200-thread race condition simulator
```

---

## 3. Schema Design Decisions

### Why 9 Tables?
The schema is decomposed to BCNF by separating concerns:

| Entity | Reason for Separation |
|---|---|
| `theatres` | Independent master entity — cinema complex info doesn't belong in `screens` |
| `screens` | Physical auditorium; has its own type/capacity independent of scheduling |
| `seats` | Static layout of a screen; seat positions never change per show |
| `movies` | Independent catalog; movie metadata is show-agnostic |
| `shows` | Specific screening event tying a movie to a screen+datetime slot |
| `users` | Independent auth entity |
| `bookings` | Groups seat reservations; separates reservation from payment |
| `show_seats` | **Hot table**: materializes every (show, seat) pair for concurrency control |
| `payments` | Separated from bookings for idempotent webhook processing |

### Why `show_seats` Is the Central Concurrency Table
Rather than updating a `seats` table directly, we pre-materialize one row per (show × seat) combination. This allows:
- **Row-level InnoDB locks** scoped to a single show, not the entire seat
- **Optimistic CAS** via the `version` column
- **Lazy hold expiration** without background jobs
- **Zero contention** between concurrent shows on the same screen

---

## 4. Concurrency Strategy Summary

```
User Request (500 concurrent)
         │
         ▼
┌─────────────────────────────┐
│  Redis SET NX EX            │  Layer 1: Distributed Mutex
│  (< 1ms, in-memory)         │  Rejects 499/500 at the gateway
└────────┬────────────────────┘
         │ (1 thread passes)
         ▼
┌─────────────────────────────┐
│  MySQL Optimistic Lock      │  Layer 2: Compare-And-Swap
│  WHERE version = @read_ver  │  UPDATE succeeds only once
└────────┬────────────────────┘
         │ (confirmed)
         ▼
┌─────────────────────────────┐
│  MySQL Pessimistic Lock     │  Layer 3: Final Commit
│  SELECT ... FOR UPDATE      │  Atomic booking confirmation
└────────┬────────────────────┘
         │
         ▼
┌─────────────────────────────┐
│  Idempotent Webhook         │  Layer 4: Payment
│  ON DUPLICATE KEY UPDATE    │  Exactly-once processing
└─────────────────────────────┘
```

---

## 5. Step-by-Step Execution Log

### Phase 1: P1 Schema & Seed ✅
- Created `bookmyshow` database with `utf8mb4` / `InnoDB`
- Defined 9 tables in FK dependency order
- Applied composite indexes: `uq_screen_slot`, `idx_shows_screen_date`, `uq_show_seat`
- Seeded: 2 theatres, 3 screens, 12 seats, 3 movies, 23 shows across 7 days
- Seeded: 5 users, 3 bookings (CONFIRMED/PENDING), 3 payments (SUCCESS/INITIATED)

### Phase 2: P2 Showtime Queries ✅
- **Query 2A**: Granular per-show listing with live seat availability count
- **Query 2B**: `GROUP_CONCAT` aggregated mobile view (movie → timings)
- **Query 2C**: Seat map with lazy-expiration-aware status display
- **Query 2D**: Theatre daily summary dashboard (occupancy %)
- EXPLAIN analysis prepended — confirms `idx_shows_screen_date` eliminates full scans

### Phase 3: Concurrency SQL Proofs ✅
1. **Optimistic Locking** — CAS via `version`; conflicting attempt returns 0 rows
2. **Pessimistic Locking** — `SELECT ... FOR UPDATE` with ordered seat locking
3. **Lazy Hold Expiration** — expired holds reclaimed in a single WHERE clause
4. **Idempotent Webhook** — `ON DUPLICATE KEY UPDATE` with state machine guards
5. **Complete Booking Flow** — all strategies combined end-to-end

### Phase 4: Load Test Infrastructure ✅
- `docker-compose.yml` — MySQL 8.0 + Redis 7 with health checks and auto-init
- `simulate_race_condition.py` — 200-thread `ThreadPoolExecutor` simulator
  - Strategy `optimistic`: pure MySQL CAS
  - Strategy `redis`: Redis `SET NX EX` + MySQL CAS
  - Verifies: exactly 1 success, 0 double-bookings, seat status = BOOKED

---

## 6. How to Reproduce

```bash
# Clone
git clone https://github.com/shubham-bawane/high-concurrency-booking-engine.git
cd high-concurrency-booking-engine

# Load schema + seed
mysql -u root -p < sql/p1_schema_and_seed.sql

# Run showtime queries
mysql -u root -p bookmyshow < sql/p2_showtimes_query.sql

# Run concurrency demos
mysql -u root -p bookmyshow < sql/concurrency_locking_demo.sql

# Run load test (requires Docker)
cd load-test
docker compose up -d
pip install mysql-connector-python redis
python simulate_race_condition.py optimistic
```

---

## 7. Normalization Summary

| Normal Form | Status | Key Proof |
|---|---|---|
| **1NF** | ✅ | All atomic values; no repeating groups; `show_seats` handles M:N |
| **2NF** | ✅ | Single-column surrogate PKs; no partial dependencies |
| **3NF** | ✅ | `shows.language` ≠ transitive dep on `movies.language` (dubbing) |
| **BCNF** | ✅ | Every FD determinant is a superkey (all candidate keys declared UNIQUE) |
