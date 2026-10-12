#!/usr/bin/env python3
"""
============================================================================
BookMyShow Race Condition Simulator
============================================================================
Fires N parallel threads, each attempting to book the EXACT SAME seat
(Show 5, Seat A1) using optimistic locking (CAS on `version` column).

Expected outcome:
  • Exactly 1 thread succeeds (books the seat)
  • N-1 threads fail gracefully (version mismatch → 0 rows affected)
  • Zero double-bookings
  • show_seats row has exactly 1 booking_id and status = 'BOOKED'

Usage:
  docker compose up -d
  pip install mysql-connector-python redis
  python simulate_race_condition.py

Configuration via environment variables:
  DB_HOST       (default: 127.0.0.1)
  DB_PORT       (default: 3306)
  DB_USER       (default: bms_user)
  DB_PASSWORD   (default: bms_password)
  DB_NAME       (default: bookmyshow)
  REDIS_HOST    (default: 127.0.0.1)
  REDIS_PORT    (default: 6379)
  NUM_THREADS   (default: 200)
  TARGET_SHOW   (default: 5)
  TARGET_SEAT   (default: 1)
============================================================================
"""

import os
import sys
import time
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field

try:
    import mysql.connector
    from mysql.connector import Error as MySQLError
except ImportError:
    print("❌ mysql-connector-python not installed. Run: pip install mysql-connector-python")
    sys.exit(1)

try:
    import redis
except ImportError:
    redis = None
    print("⚠️  redis package not installed. Redis distributed lock demo will be skipped.")
    print("   Install with: pip install redis\n")


# ============================================================================
# Configuration
# ============================================================================
@dataclass
class Config:
    db_host: str = os.getenv("DB_HOST", "127.0.0.1")
    db_port: int = int(os.getenv("DB_PORT", "3306"))
    db_user: str = os.getenv("DB_USER", "bms_user")
    db_password: str = os.getenv("DB_PASSWORD", "bms_password")
    db_name: str = os.getenv("DB_NAME", "bookmyshow")
    redis_host: str = os.getenv("REDIS_HOST", "127.0.0.1")
    redis_port: int = int(os.getenv("REDIS_PORT", "6379"))
    num_threads: int = int(os.getenv("NUM_THREADS", "200"))
    target_show: int = int(os.getenv("TARGET_SHOW", "5"))
    target_seat: int = int(os.getenv("TARGET_SEAT", "1"))
    hold_ttl_seconds: int = 600  # 10-minute hold


# ============================================================================
# Thread-safe Result Collector
# ============================================================================
@dataclass
class Results:
    lock: threading.Lock = field(default_factory=threading.Lock)
    successes: int = 0
    failures: int = 0
    errors: int = 0
    winner_thread: str = ""
    winner_booking_id: int = 0
    timings: list = field(default_factory=list)


# ============================================================================
# Database Connection Pool
# ============================================================================
def get_connection(cfg: Config):
    """Create a new MySQL connection (each thread gets its own)."""
    return mysql.connector.connect(
        host=cfg.db_host,
        port=cfg.db_port,
        user=cfg.db_user,
        password=cfg.db_password,
        database=cfg.db_name,
        autocommit=False,
        connection_timeout=10,
    )


# ============================================================================
# Strategy 1: Pure Optimistic Locking (CAS via version column)
# ============================================================================
def attempt_booking_optimistic(
    thread_name: str, cfg: Config, results: Results, user_id: int
):
    """
    Attempt to book a seat using optimistic locking:
    1. Read current version
    2. UPDATE with WHERE version = @read_version (CAS)
    3. Check ROW_COUNT: 1 = success, 0 = conflict
    """
    start = time.monotonic()
    conn = None
    try:
        conn = get_connection(cfg)
        cursor = conn.cursor(dictionary=True)

        # Step 1: Read current state
        cursor.execute(
            "SELECT version, status, locked_until FROM show_seats "
            "WHERE show_id = %s AND seat_id = %s",
            (cfg.target_show, cfg.target_seat),
        )
        row = cursor.fetchone()
        if not row:
            raise ValueError(f"show_seats row not found for show={cfg.target_show}, seat={cfg.target_seat}")

        current_version = row["version"]

        # Step 2: CAS UPDATE – hold the seat
        cursor.execute(
            """
            UPDATE show_seats
               SET status       = 'HELD',
                   locked_until = DATE_ADD(NOW(), INTERVAL %s SECOND),
                   locked_by    = %s,
                   version      = version + 1
             WHERE show_id = %s
               AND seat_id = %s
               AND version = %s
               AND (status = 'AVAILABLE'
                    OR (status = 'HELD' AND locked_until < NOW()))
            """,
            (cfg.hold_ttl_seconds, user_id, cfg.target_show, cfg.target_seat, current_version),
        )

        affected = cursor.rowcount

        if affected == 1:
            # Step 3: Create booking + confirm
            cursor.execute(
                "INSERT INTO bookings (user_id, show_id, num_seats, total_amount, status) "
                "VALUES (%s, %s, 1, 200.00, 'CONFIRMED')",
                (user_id, cfg.target_show),
            )
            booking_id = cursor.lastrowid

            cursor.execute(
                "UPDATE show_seats SET status = 'BOOKED', booking_id = %s, "
                "version = version + 1, locked_until = NULL "
                "WHERE show_id = %s AND seat_id = %s",
                (booking_id, cfg.target_show, cfg.target_seat),
            )

            conn.commit()

            with results.lock:
                results.successes += 1
                results.winner_thread = thread_name
                results.winner_booking_id = booking_id
        else:
            # CAS failed – another thread got there first
            conn.rollback()
            with results.lock:
                results.failures += 1

    except Exception as e:
        if conn:
            conn.rollback()
        with results.lock:
            results.errors += 1
        # Uncomment for debugging:
        # print(f"  [{thread_name}] ERROR: {e}")

    finally:
        elapsed = time.monotonic() - start
        with results.lock:
            results.timings.append(elapsed)
        if conn and conn.is_connected():
            conn.close()


# ============================================================================
# Strategy 2: Redis Distributed Lock + MySQL (Optional)
# ============================================================================
def attempt_booking_redis_lock(
    thread_name: str, cfg: Config, results: Results, user_id: int, redis_client
):
    """
    Attempt to book using a Redis distributed lock (SET NX EX):
    1. Try to acquire lock: SET seat_lock:<show>:<seat> <thread_id> NX EX 10
    2. If acquired → proceed with MySQL booking
    3. If not acquired → another process holds the lock
    """
    lock_key = f"seat_lock:{cfg.target_show}:{cfg.target_seat}"
    lock_value = f"{thread_name}:{uuid.uuid4().hex[:8]}"
    start = time.monotonic()
    conn = None

    try:
        # Step 1: Try to acquire Redis lock (SET NX EX)
        acquired = redis_client.set(lock_key, lock_value, nx=True, ex=10)

        if not acquired:
            with results.lock:
                results.failures += 1
            return

        # Step 2: We have the lock – book in MySQL
        conn = get_connection(cfg)
        cursor = conn.cursor(dictionary=True)

        cursor.execute(
            "SELECT status FROM show_seats WHERE show_id = %s AND seat_id = %s",
            (cfg.target_show, cfg.target_seat),
        )
        row = cursor.fetchone()

        if row and row["status"] == "AVAILABLE":
            cursor.execute(
                "INSERT INTO bookings (user_id, show_id, num_seats, total_amount, status) "
                "VALUES (%s, %s, 1, 200.00, 'CONFIRMED')",
                (user_id, cfg.target_show),
            )
            booking_id = cursor.lastrowid

            cursor.execute(
                "UPDATE show_seats SET status = 'BOOKED', booking_id = %s, "
                "version = version + 1 "
                "WHERE show_id = %s AND seat_id = %s AND status = 'AVAILABLE'",
                (booking_id, cfg.target_show, cfg.target_seat),
            )

            if cursor.rowcount == 1:
                conn.commit()
                with results.lock:
                    results.successes += 1
                    results.winner_thread = thread_name
                    results.winner_booking_id = booking_id
            else:
                conn.rollback()
                with results.lock:
                    results.failures += 1
        else:
            with results.lock:
                results.failures += 1

    except Exception as e:
        if conn:
            conn.rollback()
        with results.lock:
            results.errors += 1
    finally:
        elapsed = time.monotonic() - start
        with results.lock:
            results.timings.append(elapsed)
        # Release the Redis lock (only if we still own it)
        try:
            if redis_client.get(lock_key) == lock_value.encode():
                redis_client.delete(lock_key)
        except Exception:
            pass
        if conn and conn.is_connected():
            conn.close()


# ============================================================================
# Reset Function
# ============================================================================
def reset_target_seat(cfg: Config):
    """Reset the target seat to AVAILABLE for a clean test run."""
    conn = get_connection(cfg)
    cursor = conn.cursor()
    cursor.execute(
        "UPDATE show_seats SET status = 'AVAILABLE', booking_id = NULL, "
        "version = 1, locked_until = NULL, locked_by = NULL "
        "WHERE show_id = %s AND seat_id = %s",
        (cfg.target_show, cfg.target_seat),
    )
    conn.commit()
    conn.close()


# ============================================================================
# Verification
# ============================================================================
def verify_no_double_booking(cfg: Config, results: Results):
    """Verify exactly 1 booking exists and the seat is in BOOKED state."""
    conn = get_connection(cfg)
    cursor = conn.cursor(dictionary=True)

    # Check show_seats
    cursor.execute(
        "SELECT status, booking_id, version FROM show_seats "
        "WHERE show_id = %s AND seat_id = %s",
        (cfg.target_show, cfg.target_seat),
    )
    seat = cursor.fetchone()

    # Count bookings for this show+seat
    cursor.execute(
        "SELECT COUNT(*) AS cnt FROM show_seats "
        "WHERE show_id = %s AND seat_id = %s AND status = 'BOOKED'",
        (cfg.target_show, cfg.target_seat),
    )
    booked_count = cursor.fetchone()["cnt"]

    conn.close()

    print("\n" + "=" * 70)
    print("VERIFICATION RESULTS")
    print("=" * 70)
    print(f"  Seat status:      {seat['status']}")
    print(f"  Booking ID:       {seat['booking_id']}")
    print(f"  Version:          {seat['version']}")
    print(f"  Booked count:     {booked_count}")

    passed = (
        seat["status"] == "BOOKED"
        and booked_count == 1
        and results.successes == 1
    )

    if passed:
        print("\n  ✅ PASS: Zero double-bookings. Exactly 1 winner.")
    else:
        print("\n  ❌ FAIL: Double-booking detected or unexpected state!")
        print(f"     Successes: {results.successes} (expected 1)")
        print(f"     Booked rows: {booked_count} (expected 1)")

    return passed


# ============================================================================
# Main Runner
# ============================================================================
def run_test(strategy: str = "optimistic"):
    cfg = Config()

    print("=" * 70)
    print(f"BookMyShow Race Condition Simulator")
    print(f"Strategy: {strategy.upper()}")
    print("=" * 70)
    print(f"  Threads:     {cfg.num_threads}")
    print(f"  Target:      Show {cfg.target_show}, Seat {cfg.target_seat}")
    print(f"  DB:          {cfg.db_host}:{cfg.db_port}/{cfg.db_name}")
    if strategy == "redis" and redis:
        print(f"  Redis:       {cfg.redis_host}:{cfg.redis_port}")
    print()

    # Reset seat
    print("🔄 Resetting target seat to AVAILABLE...")
    reset_target_seat(cfg)

    results = Results()

    redis_client = None
    if strategy == "redis" and redis:
        redis_client = redis.Redis(host=cfg.redis_host, port=cfg.redis_port, db=0)
        redis_client.delete(f"seat_lock:{cfg.target_show}:{cfg.target_seat}")

    # Fire all threads simultaneously
    print(f"🚀 Launching {cfg.num_threads} concurrent booking attempts...\n")
    overall_start = time.monotonic()

    with ThreadPoolExecutor(max_workers=cfg.num_threads) as executor:
        futures = []
        for i in range(cfg.num_threads):
            thread_name = f"Thread-{i+1:03d}"
            user_id = (i % 5) + 1  # Rotate through 5 users

            if strategy == "redis" and redis_client:
                futures.append(
                    executor.submit(
                        attempt_booking_redis_lock,
                        thread_name, cfg, results, user_id, redis_client,
                    )
                )
            else:
                futures.append(
                    executor.submit(
                        attempt_booking_optimistic,
                        thread_name, cfg, results, user_id,
                    )
                )

        # Wait for all to complete
        for future in as_completed(futures):
            future.result()  # Propagate any unhandled exceptions

    overall_elapsed = time.monotonic() - overall_start

    # Report
    print("=" * 70)
    print("RACE CONDITION RESULTS")
    print("=" * 70)
    print(f"  Total threads:    {cfg.num_threads}")
    print(f"  ✅ Successes:     {results.successes}")
    print(f"  ❌ Conflicts:     {results.failures}")
    print(f"  ⚠️  Errors:        {results.errors}")
    print(f"  🏆 Winner:        {results.winner_thread} (booking #{results.winner_booking_id})")
    print(f"  ⏱️  Total time:    {overall_elapsed:.3f}s")
    if results.timings:
        avg_time = sum(results.timings) / len(results.timings)
        max_time = max(results.timings)
        min_time = min(results.timings)
        print(f"  ⏱️  Avg latency:   {avg_time*1000:.1f}ms")
        print(f"  ⏱️  Min latency:   {min_time*1000:.1f}ms")
        print(f"  ⏱️  Max latency:   {max_time*1000:.1f}ms")

    # Verify
    passed = verify_no_double_booking(cfg, results)

    return 0 if passed else 1


# ============================================================================
# Entry Point
# ============================================================================
if __name__ == "__main__":
    strategy = sys.argv[1] if len(sys.argv) > 1 else "optimistic"

    if strategy not in ("optimistic", "redis"):
        print(f"Usage: {sys.argv[0]} [optimistic|redis]")
        print("  optimistic  – CAS via MySQL version column (default)")
        print("  redis       – Redis SET NX EX distributed lock + MySQL")
        sys.exit(1)

    exit_code = run_test(strategy)
    sys.exit(exit_code)
