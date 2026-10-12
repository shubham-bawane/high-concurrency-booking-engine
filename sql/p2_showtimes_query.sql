-- ============================================================================
-- BookMyShow High-Concurrency Ticketing Engine
-- Task P2: Showtime Lookup Queries + EXPLAIN Analysis
-- Target: MySQL 8.0+ (run against `bookmyshow` database)
-- ============================================================================

USE bookmyshow;

-- ============================================================================
-- 0. EXPLAIN ANALYSIS – Verify Index Usage Before Running Queries
-- ============================================================================
-- These EXPLAIN statements prove that our covering indexes eliminate
-- full table scans for the primary showtime lookup pattern.

-- 0A. Verify idx_screens_theatre is used to find screens for a theatre
EXPLAIN
SELECT screen_id, screen_number, screen_type
  FROM screens
 WHERE theatre_id = 1;

-- 0B. Verify idx_shows_screen_date is used for date-filtered show lookups
EXPLAIN
SELECT sh.show_id, sh.start_time, sh.end_time, sh.format, sh.language
  FROM shows sh
 WHERE sh.screen_id = 1
   AND sh.show_date = '2026-10-12'
 ORDER BY sh.start_time;

-- 0C. Full join EXPLAIN for the primary P2A query pattern
EXPLAIN
SELECT sh.show_id, m.title, sh.language, sh.format,
       sc.screen_number, sc.screen_type,
       sh.show_date, sh.start_time, sh.end_time, sh.base_price
  FROM shows sh
  JOIN screens sc ON sh.screen_id = sc.screen_id
  JOIN movies  m  ON sh.movie_id  = m.movie_id
 WHERE sc.theatre_id = 1
   AND sh.show_date  = '2026-10-12'
 ORDER BY m.title, sh.start_time;


-- ============================================================================
-- QUERY 2A: Granular Showtime Listing
-- ============================================================================
-- Lists every individual show running at a given theatre on a specific date.
-- Results are ordered by movie title, then start_time for chronological view.
--
-- Parameters (replace with desired values):
--   @target_theatre_id = 1   (PVR Phoenix Mall, Mumbai)
--   @target_date       = '2026-10-12'
-- ============================================================================

SET @target_theatre_id = 1;
SET @target_date       = '2026-10-12';

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT 'QUERY 2A: All Shows at Theatre on Date (Granular View)' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

SELECT
    sh.show_id                                          AS `Show ID`,
    m.title                                             AS `Movie`,
    CONCAT(sh.language, ' • ', sh.format)               AS `Lang / Format`,
    sc.screen_number                                    AS `Screen`,
    sc.screen_type                                      AS `Screen Type`,
    sh.show_date                                        AS `Date`,
    TIME_FORMAT(sh.start_time, '%h:%i %p')              AS `Start`,
    TIME_FORMAT(sh.end_time,   '%h:%i %p')              AS `End`,
    CONCAT('₹', FORMAT(sh.base_price, 0))               AS `Base Price`,
    m.certification                                     AS `Cert`,
    CONCAT(m.duration_mins, ' min')                     AS `Duration`,
    -- Seat availability subquery for real-time counts
    (SELECT COUNT(*)
       FROM show_seats ss
      WHERE ss.show_id = sh.show_id
        AND (ss.status = 'AVAILABLE'
             OR (ss.status = 'HELD' AND ss.locked_until < NOW()))
    )                                                   AS `Avail Seats`
FROM shows   sh
JOIN screens sc ON sh.screen_id = sc.screen_id
JOIN movies  m  ON sh.movie_id  = m.movie_id
WHERE sc.theatre_id = @target_theatre_id
  AND sh.show_date  = @target_date
ORDER BY m.title ASC, sh.start_time ASC;


-- ============================================================================
-- QUERY 2B: UI-Aggregated View (BookMyShow Mobile Style)
-- ============================================================================
-- Groups shows by movie, producing one row per movie with comma-separated
-- showtimes. Mimics the BookMyShow app's movie listing screen:
--
--   Pushpa 3: The Rampage  |  Telugu • 2D  |  09:00 AM, 02:00 PM
--   Jawan 2                |  Hindi • 2D   |  01:00 PM
--   Stree 3                |  Hindi • IMAX |  10:00 AM
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT 'QUERY 2B: Aggregated View (BookMyShow Mobile Style)' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

SELECT
    m.title                                                 AS `Movie`,
    m.certification                                         AS `Cert`,
    CONCAT(m.duration_mins, ' min')                         AS `Duration`,
    CONCAT(sh.language, ' • ', sh.format)                   AS `Lang / Format`,
    CONCAT('Screen ', sc.screen_number, ' (', sc.screen_type, ')')
                                                            AS `Screen`,
    GROUP_CONCAT(
        TIME_FORMAT(sh.start_time, '%h:%i %p')
        ORDER BY sh.start_time ASC
        SEPARATOR ', '
    )                                                       AS `Show Timings`,
    CONCAT('₹', FORMAT(MIN(sh.base_price), 0), ' onwards')  AS `Price`
FROM shows   sh
JOIN screens sc ON sh.screen_id = sc.screen_id
JOIN movies  m  ON sh.movie_id  = m.movie_id
WHERE sc.theatre_id = @target_theatre_id
  AND sh.show_date  = @target_date
GROUP BY m.movie_id, m.title, m.certification, m.duration_mins,
         sh.language, sh.format,
         sc.screen_id, sc.screen_number, sc.screen_type
ORDER BY m.title ASC;


-- ============================================================================
-- QUERY 2C: Available Seat Map for a Specific Show
-- ============================================================================
-- Bonus query: Shows the seat map with real-time status for a selected show.
-- Useful for the seat selection screen in the booking flow.
-- ============================================================================

SET @target_show_id = 1;

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT CONCAT('QUERY 2C: Seat Map for Show #', @target_show_id) AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

SELECT
    s.row_label                                            AS `Row`,
    s.seat_number                                          AS `Seat #`,
    s.seat_category                                        AS `Category`,
    ss.status                                              AS `Status`,
    CASE
        WHEN ss.status = 'AVAILABLE' THEN '🟢 Available'
        WHEN ss.status = 'HELD' AND ss.locked_until >= NOW() THEN '🟡 Held'
        WHEN ss.status = 'HELD' AND ss.locked_until < NOW()  THEN '🟢 Expired Hold'
        WHEN ss.status = 'BOOKED'    THEN '🔴 Booked'
    END                                                    AS `Display Status`,
    CONCAT('₹', FORMAT(sh.base_price * s.price_multiplier, 0))
                                                           AS `Price`,
    COALESCE(ss.locked_until, '-')                         AS `Lock Expires`
FROM show_seats ss
JOIN seats     s  ON ss.seat_id  = s.seat_id
JOIN shows     sh ON ss.show_id  = sh.show_id
WHERE ss.show_id = @target_show_id
ORDER BY s.row_label ASC, s.seat_number ASC;


-- ============================================================================
-- QUERY 2D: Theatre-Level Daily Summary
-- ============================================================================
-- Shows total shows, unique movies, and overall seat occupancy for a theatre
-- on a given date. Useful for theatre manager dashboards.
-- ============================================================================

SELECT '═══════════════════════════════════════════════════════════════' AS '';
SELECT 'QUERY 2D: Theatre Daily Summary Dashboard' AS '';
SELECT '═══════════════════════════════════════════════════════════════' AS '';

SELECT
    t.name                                                  AS `Theatre`,
    t.city                                                  AS `City`,
    @target_date                                            AS `Date`,
    COUNT(DISTINCT sh.show_id)                              AS `Total Shows`,
    COUNT(DISTINCT sh.movie_id)                             AS `Unique Movies`,
    SUM(CASE WHEN ss.status = 'BOOKED' THEN 1 ELSE 0 END)  AS `Booked Seats`,
    SUM(CASE WHEN ss.status = 'HELD'   THEN 1 ELSE 0 END)  AS `Held Seats`,
    SUM(CASE WHEN ss.status = 'AVAILABLE' THEN 1 ELSE 0 END) AS `Available Seats`,
    CONCAT(
        ROUND(
            SUM(CASE WHEN ss.status = 'BOOKED' THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(ss.show_seat_id), 0),
            1
        ), '%'
    )                                                       AS `Occupancy Rate`
FROM theatres t
JOIN screens  sc ON t.theatre_id  = sc.theatre_id
JOIN shows    sh ON sc.screen_id  = sh.screen_id AND sh.show_date = @target_date
LEFT JOIN show_seats ss ON sh.show_id = ss.show_id
WHERE t.theatre_id = @target_theatre_id
GROUP BY t.theatre_id, t.name, t.city;


SELECT '✅ P2 Showtime Queries executed successfully.' AS result;
