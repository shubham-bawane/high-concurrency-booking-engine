-- ============================================================================
-- BookMyShow High-Concurrency Ticketing Engine
-- Concurrency Locking & Webhook Idempotency Demonstrations
-- Target: MySQL 8.0+ with InnoDB (requires REPEATABLE READ or SERIALIZABLE)
-- ============================================================================

USE bookmyshow;

-- ============================================================================
-- STRATEGY OVERVIEW
-- ============================================================================
--
--  ┌──────────────────┐     ┌──────────────────┐     ┌──────────────────┐
--  │  1. OPTIMISTIC   │     │  2. PESSIMISTIC   │     │  3. LAZY HOLD    │
--  │     LOCKING      │     │     LOCKING       │     │    EXPIRATION    │
--  │                  │     │                  │     │                  │
--  │ • CAS via        │     │ • SELECT...FOR   │     │ • Timed locks    │
--  │   version col    │     │   UPDATE         │     │ • Auto-release   │
--  │ • No lock wait   │     │ • Row-level lock │     │   on timeout     │
--  │ • Retry on fail  │     │ • Deadlock-safe  │     │ • No cron needed │
--  └──────────────────┘     └──────────────────┘     └──────────────────┘
--
--  ┌──────────────────┐
--  │  4. IDEMPOTENT   │
--  │     WEBHOOKS     │
--  │                  │
--  │ • Unique key on  │
--  │   idempotency_key│
--  │ • ON DUPLICATE   │
--  │   KEY UPDATE     │
--  └──────────────────┘
-- ============================================================================


-- ============================================================================
-- 1. OPTIMISTIC LOCKING (Compare-And-Swap via `version` column)
-- ============================================================================
-- How it works:
--   1. Application reads the seat row, capturing current `version`.
--   2. UPDATE includes `WHERE version = @captured_version`.
--   3. If ROW_COUNT() = 0, another transaction modified the row first → retry.
--   4. If ROW_COUNT() = 1, the seat was successfully claimed.
--
-- Advantages:
--   • No lock contention or wait queues
--   • Scales well under moderate contention
-- Disadvantages:
--   • High retry rate under extreme contention (500 users → 1 seat)
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT '1. OPTIMISTIC LOCKING DEMO' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

-- Setup: Ensure Show 2, Seat A1 (seat_id=1) is AVAILABLE for this demo
UPDATE show_seats
   SET status = 'AVAILABLE', booking_id = NULL, version = 1,
       locked_until = NULL, locked_by = NULL
 WHERE show_id = 2 AND seat_id = 1;

-- Step 1: Read current state (simulates application fetching seat data)
SELECT @current_version := version,
       @current_status  := status
  FROM show_seats
 WHERE show_id = 2 AND seat_id = 1;

SELECT @current_version AS 'Captured Version', @current_status AS 'Current Status';

-- Step 2: Attempt to HOLD the seat using CAS (Compare-And-Swap)
-- The WHERE clause includes version = @current_version as the CAS guard
START TRANSACTION;

    UPDATE show_seats
       SET status       = 'HELD',
           locked_until = DATE_ADD(NOW(), INTERVAL 10 MINUTE),
           locked_by    = 4,               -- User 4 (Sneha)
           version      = version + 1      -- Increment version atomically
     WHERE show_id = 2
       AND seat_id = 1
       AND version = @current_version      -- CAS guard
       AND (status = 'AVAILABLE'
            OR (status = 'HELD' AND locked_until < NOW()));

    -- Check if the CAS succeeded
    SELECT ROW_COUNT() AS rows_affected;
    -- If rows_affected = 1 → Success, commit
    -- If rows_affected = 0 → Conflict, rollback and retry

COMMIT;

-- Verify the seat is now HELD
SELECT show_id, seat_id, status, version, locked_until, locked_by
  FROM show_seats
 WHERE show_id = 2 AND seat_id = 1;

-- Step 3: Simulate a CONFLICTING attempt (different user, stale version)
-- This should fail because version has already been incremented
START TRANSACTION;

    UPDATE show_seats
       SET status       = 'HELD',
           locked_until = DATE_ADD(NOW(), INTERVAL 10 MINUTE),
           locked_by    = 5,               -- User 5 (Vikram) – late arrival
           version      = version + 1
     WHERE show_id = 2
       AND seat_id = 1
       AND version = @current_version      -- Stale version → will NOT match
       AND (status = 'AVAILABLE'
            OR (status = 'HELD' AND locked_until < NOW()));

    SELECT ROW_COUNT() AS 'Conflicting Attempt Result (expect 0)';
    -- Result: 0 rows affected → Vikram's attempt correctly rejected

COMMIT;

-- Final state: Sneha still holds the seat
SELECT show_id, seat_id, status, version, locked_by,
       'Sneha holds the seat, Vikram was rejected' AS note
  FROM show_seats
 WHERE show_id = 2 AND seat_id = 1;


-- ============================================================================
-- 2. PESSIMISTIC LOCKING (SELECT ... FOR UPDATE)
-- ============================================================================
-- How it works:
--   1. BEGIN a transaction.
--   2. SELECT ... FOR UPDATE acquires an exclusive row-level lock.
--   3. Other transactions trying to lock the same row BLOCK until we COMMIT.
--   4. Deadlock prevention: always lock rows in consistent ORDER BY seat_id.
--
-- Advantages:
--   • Guaranteed success for the lock holder (no retries needed)
--   • Simple mental model
-- Disadvantages:
--   • Lock contention under high concurrency → throughput bottleneck
--   • Risk of deadlocks if locking order is inconsistent
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT '2. PESSIMISTIC LOCKING DEMO' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

-- Setup: Reset Show 2, Seats A1 and A2 to AVAILABLE
UPDATE show_seats
   SET status = 'AVAILABLE', booking_id = NULL, version = 1,
       locked_until = NULL, locked_by = NULL
 WHERE show_id = 2 AND seat_id IN (1, 2);

-- TRANSACTION: User 1 (Arjun) wants to book seats A1 and A2 for Show 2

START TRANSACTION;

    -- Step 1: Acquire exclusive locks on target seats
    -- ORDER BY seat_id prevents deadlocks when multiple transactions
    -- attempt to lock overlapping seat sets
    SELECT show_seat_id, seat_id, status, version
      FROM show_seats
     WHERE show_id = 2
       AND seat_id IN (1, 2)
       AND (status = 'AVAILABLE'
            OR (status = 'HELD' AND locked_until < NOW()))
     ORDER BY seat_id ASC
       FOR UPDATE;
    -- At this point, rows are EXCLUSIVELY LOCKED.
    -- Any other transaction doing FOR UPDATE on the same rows will WAIT.

    -- Step 2: Create the booking
    INSERT INTO bookings (user_id, show_id, num_seats, total_amount, status)
    VALUES (1, 2, 2, 440.00, 'CONFIRMED');

    SET @new_booking_id = LAST_INSERT_ID();

    -- Step 3: Update seat statuses atomically
    UPDATE show_seats
       SET status     = 'BOOKED',
           booking_id = @new_booking_id,
           version    = version + 1
     WHERE show_id = 2
       AND seat_id IN (1, 2);

    -- Verify within transaction
    SELECT ss.seat_id, s.row_label, s.seat_number,
           ss.status, ss.booking_id, ss.version
      FROM show_seats ss
      JOIN seats s ON ss.seat_id = s.seat_id
     WHERE ss.show_id = 2
       AND ss.seat_id IN (1, 2);

COMMIT;
-- Locks are released here. Other transactions can now proceed.

SELECT 'Pessimistic lock demo complete. Seats A1,A2 booked for Show 2.' AS result;


-- ============================================================================
-- 3. LAZY HOLD EXPIRATION
-- ============================================================================
-- How it works:
--   Instead of a background cron job releasing expired holds, we check
--   `locked_until` at QUERY TIME. A seat is considered available if:
--     status = 'AVAILABLE'
--     OR (status = 'HELD' AND locked_until < NOW())
--
-- This eliminates the need for a periodic cleanup job and ensures that
-- expired holds are immediately available for new users.
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT '3. LAZY HOLD EXPIRATION DEMO' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

-- Setup: Simulate an expired hold on Show 4, Seat A1 (seat_id=9)
UPDATE show_seats
   SET status       = 'HELD',
       locked_until = DATE_SUB(NOW(), INTERVAL 5 MINUTE),  -- Expired 5 min ago
       locked_by    = 3,                                    -- Rahul abandoned
       version      = 2
 WHERE show_id = 4 AND seat_id = 9;

-- Before: The seat LOOKS held in raw data
SELECT seat_id, status, locked_until,
       CASE WHEN locked_until < NOW() THEN 'EXPIRED' ELSE 'ACTIVE' END AS hold_state
  FROM show_seats
 WHERE show_id = 4 AND seat_id = 9;

-- The LAZY EXPIRATION query: treat expired holds as available
-- This is the WHERE clause used in ALL booking flows
SELECT ss.show_seat_id, ss.seat_id, s.row_label, s.seat_number,
       ss.status AS raw_status,
       CASE
           WHEN ss.status = 'AVAILABLE' THEN 'AVAILABLE'
           WHEN ss.status = 'HELD' AND ss.locked_until < NOW() THEN 'AVAILABLE (expired hold)'
           WHEN ss.status = 'HELD' AND ss.locked_until >= NOW() THEN 'HELD (active)'
           WHEN ss.status = 'BOOKED' THEN 'BOOKED'
       END AS effective_status
  FROM show_seats ss
  JOIN seats s ON ss.seat_id = s.seat_id
 WHERE ss.show_id = 4
   AND (ss.status = 'AVAILABLE'
        OR (ss.status = 'HELD' AND ss.locked_until < NOW()))
 ORDER BY s.row_label, s.seat_number;

-- Now a new user can claim the expired-hold seat via optimistic locking
START TRANSACTION;

    UPDATE show_seats
       SET status       = 'HELD',
           locked_until = DATE_ADD(NOW(), INTERVAL 10 MINUTE),
           locked_by    = 5,     -- Vikram claims the expired seat
           version      = version + 1
     WHERE show_id = 4
       AND seat_id = 9
       AND (status = 'AVAILABLE'
            OR (status = 'HELD' AND locked_until < NOW()))
       AND version = 2;          -- CAS guard

    SELECT ROW_COUNT() AS 'Vikram reclaimed expired hold (expect 1)';

COMMIT;

-- Verify: Vikram now holds the seat with a fresh lock
SELECT seat_id, status, locked_by, locked_until, version
  FROM show_seats
 WHERE show_id = 4 AND seat_id = 9;


-- ============================================================================
-- 4. IDEMPOTENT PAYMENT WEBHOOK (ON DUPLICATE KEY UPDATE)
-- ============================================================================
-- How it works:
--   Payment gateways (Razorpay, Stripe) send webhooks that may be retried.
--   The `idempotency_key` UNIQUE constraint ensures that:
--     • First insert: Creates the payment record normally.
--     • Subsequent retries: Hit ON DUPLICATE KEY UPDATE, which only updates
--       if the new status represents a valid state transition.
--   This guarantees exactly-once payment processing semantics.
--
-- Valid state transitions:
--   INITIATED → SUCCESS
--   INITIATED → FAILED
--   FAILED    → SUCCESS (retry after transient failure)
--   SUCCESS   → REFUNDED
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT '4. IDEMPOTENT WEBHOOK DEMO' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

-- Setup: Create a fresh booking for this demo
INSERT INTO bookings (user_id, show_id, num_seats, total_amount, status)
VALUES (4, 5, 1, 200.00, 'PENDING');

SET @demo_booking_id = LAST_INSERT_ID();

-- Webhook Attempt 1: First delivery → INSERT succeeds
INSERT INTO payments (booking_id, idempotency_key, gateway, gateway_txn_id, amount, currency, status, paid_at)
VALUES (@demo_booking_id, CONCAT('idem_demo_', @demo_booking_id), 'RAZORPAY', 'pay_RPay_DEMO001', 200.00, 'INR', 'SUCCESS', NOW())
ON DUPLICATE KEY UPDATE
    status         = CASE
                         -- Only allow valid state transitions
                         WHEN VALUES(status) = 'SUCCESS' AND status IN ('INITIATED', 'FAILED')
                             THEN 'SUCCESS'
                         WHEN VALUES(status) = 'FAILED' AND status = 'INITIATED'
                             THEN 'FAILED'
                         WHEN VALUES(status) = 'REFUNDED' AND status = 'SUCCESS'
                             THEN 'REFUNDED'
                         ELSE status  -- Ignore invalid transitions
                     END,
    gateway_txn_id = COALESCE(VALUES(gateway_txn_id), gateway_txn_id),
    paid_at        = COALESCE(VALUES(paid_at), paid_at),
    updated_at     = NOW();

SELECT 'Webhook Attempt 1' AS attempt,
       payment_id, idempotency_key, status, gateway_txn_id
  FROM payments
 WHERE idempotency_key = CONCAT('idem_demo_', @demo_booking_id);

-- Webhook Attempt 2: Retry (duplicate delivery) → ON DUPLICATE KEY fires
-- Status remains SUCCESS because SUCCESS → SUCCESS is a no-op
INSERT INTO payments (booking_id, idempotency_key, gateway, gateway_txn_id, amount, currency, status, paid_at)
VALUES (@demo_booking_id, CONCAT('idem_demo_', @demo_booking_id), 'RAZORPAY', 'pay_RPay_DEMO001', 200.00, 'INR', 'SUCCESS', NOW())
ON DUPLICATE KEY UPDATE
    status         = CASE
                         WHEN VALUES(status) = 'SUCCESS' AND status IN ('INITIATED', 'FAILED')
                             THEN 'SUCCESS'
                         WHEN VALUES(status) = 'FAILED' AND status = 'INITIATED'
                             THEN 'FAILED'
                         WHEN VALUES(status) = 'REFUNDED' AND status = 'SUCCESS'
                             THEN 'REFUNDED'
                         ELSE status
                     END,
    gateway_txn_id = COALESCE(VALUES(gateway_txn_id), gateway_txn_id),
    paid_at        = COALESCE(VALUES(paid_at), paid_at),
    updated_at     = NOW();

SELECT 'Webhook Attempt 2 (retry)' AS attempt,
       payment_id, idempotency_key, status, gateway_txn_id,
       'Status unchanged – idempotent!' AS note
  FROM payments
 WHERE idempotency_key = CONCAT('idem_demo_', @demo_booking_id);

-- Also update the booking status to CONFIRMED
UPDATE bookings SET status = 'CONFIRMED' WHERE booking_id = @demo_booking_id;


-- ============================================================================
-- 5. COMPREHENSIVE BOOKING FLOW (Combining All Strategies)
-- ============================================================================
-- This demonstrates the complete flow that the application server executes:
--   1. Check seat availability (lazy expiration)
--   2. Hold seats (optimistic locking with CAS)
--   3. Create pending booking
--   4. Process payment (idempotent webhook)
--   5. Confirm booking (pessimistic lock for final commit)
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT '5. COMPLETE BOOKING FLOW' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

-- Target: Show 6, Seats A1 and A2 on Screen 1 (seat_ids 1,2)
-- User: User 2 (Priya)

-- Reset seats for clean demo
UPDATE show_seats
   SET status = 'AVAILABLE', booking_id = NULL, version = 1,
       locked_until = NULL, locked_by = NULL
 WHERE show_id = 6 AND seat_id IN (1, 2);

-- STEP 1: Check availability with lazy expiration
SELECT seat_id, status,
       CASE
           WHEN status = 'AVAILABLE' THEN 'Can book'
           WHEN status = 'HELD' AND locked_until < NOW() THEN 'Can book (expired hold)'
           ELSE 'Unavailable'
       END AS availability
  FROM show_seats
 WHERE show_id = 6
   AND seat_id IN (1, 2)
   AND (status = 'AVAILABLE' OR (status = 'HELD' AND locked_until < NOW()));

-- STEP 2: Hold seats via optimistic locking
START TRANSACTION;

    UPDATE show_seats
       SET status       = 'HELD',
           locked_until = DATE_ADD(NOW(), INTERVAL 10 MINUTE),
           locked_by    = 2,
           version      = version + 1
     WHERE show_id = 6
       AND seat_id IN (1, 2)
       AND version = 1
       AND (status = 'AVAILABLE' OR (status = 'HELD' AND locked_until < NOW()));

    SELECT ROW_COUNT() AS 'Seats held (expect 2)';

    -- STEP 3: Create pending booking
    INSERT INTO bookings (user_id, show_id, num_seats, total_amount, status)
    VALUES (2, 6, 2, 440.00, 'PENDING');

    SET @flow_booking_id = LAST_INSERT_ID();

COMMIT;

-- STEP 4: Payment webhook arrives (idempotent)
INSERT INTO payments (booking_id, idempotency_key, gateway, gateway_txn_id, amount, currency, status, paid_at)
VALUES (@flow_booking_id, CONCAT('idem_flow_', @flow_booking_id), 'UPI', 'upi_txn_FLOW001', 440.00, 'INR', 'SUCCESS', NOW())
ON DUPLICATE KEY UPDATE
    status         = CASE
                         WHEN VALUES(status) = 'SUCCESS' AND status IN ('INITIATED', 'FAILED') THEN 'SUCCESS'
                         ELSE status
                     END,
    gateway_txn_id = COALESCE(VALUES(gateway_txn_id), gateway_txn_id),
    paid_at        = COALESCE(VALUES(paid_at), paid_at),
    updated_at     = NOW();

-- STEP 5: Confirm booking (pessimistic lock for atomicity)
START TRANSACTION;

    SELECT show_seat_id FROM show_seats
     WHERE show_id = 6 AND seat_id IN (1, 2)
     ORDER BY seat_id FOR UPDATE;

    UPDATE show_seats
       SET status     = 'BOOKED',
           booking_id = @flow_booking_id,
           version    = version + 1,
           locked_until = NULL
     WHERE show_id = 6 AND seat_id IN (1, 2);

    UPDATE bookings SET status = 'CONFIRMED' WHERE booking_id = @flow_booking_id;

COMMIT;

-- Final verification
SELECT '--- Final Booking State ---' AS '';
SELECT b.booking_id, u.full_name, b.status AS booking_status,
       b.total_amount, b.num_seats
  FROM bookings b
  JOIN users u ON b.user_id = u.user_id
 WHERE b.booking_id = @flow_booking_id;

SELECT '--- Final Seat State ---' AS '';
SELECT ss.seat_id, s.row_label, s.seat_number,
       ss.status, ss.booking_id, ss.version
  FROM show_seats ss
  JOIN seats s ON ss.seat_id = s.seat_id
 WHERE ss.show_id = 6 AND ss.seat_id IN (1, 2);

SELECT '--- Payment Record ---' AS '';
SELECT payment_id, idempotency_key, gateway, gateway_txn_id, amount, status
  FROM payments
 WHERE booking_id = @flow_booking_id;

SELECT '✅ Concurrency & Webhook demos executed successfully.' AS result;
