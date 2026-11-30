-- ===========================================================================
--  CS 410/510 Databases  ·  Fall 2026  ·  Boise State University
--  ACID transactions — live two-session demonstration
--  Elmasri & Navathe, Ch. 20 & 21
-- ---------------------------------------------------------------------------
--  HOW TO RUN THIS
--
--  Open TWO mysql clients against the same server. Call them A and B.
--  In each one:   USE university_tx;
--  Then work down the file, running each block in the session it is
--  labeled for, in the order the step numbers give. Do not paste a whole
--  demo at once — the whole point is the interleaving.
--
--  Every demo begins with "CALL reset_demo();" (run it in either session,
--  with no transaction open) so the demos are independent and repeatable.
-- ===========================================================================


-- ===========================================================================
--  SECTION 0 — BOOTSTRAP.  Run once, in session A only.
-- ===========================================================================

DROP DATABASE IF EXISTS university_tx;
CREATE DATABASE university_tx;
USE university_tx;

CREATE TABLE COURSE (
    CourseID  CHAR(5)      PRIMARY KEY,
    Title     VARCHAR(60)  NOT NULL,
    Capacity  INT          NOT NULL,
    Enrolled  INT          NOT NULL DEFAULT 0,
    CONSTRAINT cap_positive CHECK (Capacity > 0)
    -- NOTE: the seat constraint CHECK (Enrolled <= Capacity) is deliberately
    -- NOT here yet. Demo 8 adds it, so that demos 1-3 can misbehave visibly.
) ENGINE = InnoDB;

CREATE TABLE STUDENT (
    StudentID CHAR(5)      PRIMARY KEY,
    Name      VARCHAR(60)  NOT NULL,
    Credits   INT          NOT NULL DEFAULT 0
) ENGINE = InnoDB;

CREATE TABLE ENROLLED_IN (
    StudentID CHAR(5),
    CourseID  CHAR(5),
    Grade     CHAR(2) NULL,
    PRIMARY KEY (StudentID, CourseID),
    FOREIGN KEY (StudentID) REFERENCES STUDENT(StudentID),
    FOREIGN KEY (CourseID)  REFERENCES COURSE(CourseID)
) ENGINE = InnoDB;

-- A reset procedure, so every demo starts from the same known state.
DROP PROCEDURE IF EXISTS reset_demo;
CREATE PROCEDURE reset_demo()
BEGIN
    DELETE FROM ENROLLED_IN;
    DELETE FROM STUDENT;
    DELETE FROM COURSE;
    INSERT INTO COURSE VALUES
        ('CS410','Introduction to Databases', 30, 29),   -- one seat left
        ('CS452','Computer Graphics',         25, 12);
    INSERT INTO STUDENT VALUES
        ('S1001','Ada',    12),
        ('S1002','Grace',   9),
        ('S1003','Alan',   15);
    INSERT INTO ENROLLED_IN VALUES ('S1001','CS452',NULL);
END;

CALL reset_demo();

-- Useful one-liners to keep handy in both sessions:
--   SELECT * FROM COURSE;
--   SELECT @@transaction_isolation, @@autocommit;
--   SELECT CONNECTION_ID();


-- ===========================================================================
--  DEMO 1 — DIRTY READ.  Only possible at READ UNCOMMITTED.
--  A reads a value that B has not committed, and that B can still erase.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
SET SESSION TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
START TRANSACTION;
SELECT Enrolled FROM COURSE WHERE CourseID = 'CS410';     -- expect 29

-- [B] step 2
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
-- B does NOT commit. Leave this session sitting here.

-- [A] step 3
SELECT Enrolled FROM COURSE WHERE CourseID = 'CS410';     -- expect 30  <-- DIRTY
-- A has now read a value that exists in no committed state of the database.

-- [B] step 4
ROLLBACK;        -- B changes its mind. The 30 never existed.

-- [A] step 5
SELECT Enrolled FROM COURSE WHERE CourseID = 'CS410';     -- expect 29 again
COMMIT;
-- A acted on a number that was never true. That is the dirty read.


-- ===========================================================================
--  DEMO 2 — NON-REPEATABLE READ.  Permitted at READ COMMITTED.
--  The same query, inside one transaction, returns two different values.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
SELECT Enrolled FROM COURSE WHERE CourseID = 'CS410';     -- expect 29

-- [B] step 2
START TRANSACTION;
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
COMMIT;                                                    -- B commits this time

-- [A] step 3  — same statement, same open transaction
SELECT Enrolled FROM COURSE WHERE CourseID = 'CS410';     -- expect 30  <-- CHANGED
COMMIT;
-- Nothing A did caused the value to change. A cannot reason about its own
-- earlier reads any more.


-- ===========================================================================
--  DEMO 3 — REPEATABLE READ, AND THE LOST UPDATE IT DOES NOT PREVENT.
--  This is the central demo. Run it slowly.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ;   -- the MySQL default
START TRANSACTION;
SELECT Enrolled, Capacity FROM COURSE WHERE CourseID = 'CS410';
-- expect 29 / 30.  A's snapshot is now FIXED at this instant.
-- A concludes: "one seat left, I may register my student."

-- [B] step 2
SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
SELECT Enrolled, Capacity FROM COURSE WHERE CourseID = 'CS410';   -- also 29 / 30
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
COMMIT;                                       -- B takes the last seat. Enrolled = 30.

-- [A] step 3  — A re-reads, still inside the same transaction
SELECT Enrolled, Capacity FROM COURSE WHERE CourseID = 'CS410';
-- expect 29 / 30 STILL.  The read is repeatable, exactly as promised.
-- But it is now stale: the committed value is 30.

-- [A] step 4  — A acts on its (consistent, obsolete) decision
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
SELECT Enrolled, Capacity FROM COURSE WHERE CourseID = 'CS410';
-- expect 31 / 30.  <-- OVERSOLD
-- Why 31 and not 30? Because an UPDATE performs a *current* read, not a
-- snapshot read. It sees B's committed 30 and adds one.
COMMIT;

-- [either session] confirm the damage
SELECT CourseID, Capacity, Enrolled, (Enrolled > Capacity) AS oversold
  FROM COURSE WHERE CourseID = 'CS410';


-- ===========================================================================
--  DEMO 4 — FIX 1: PUT THE DECISION INSIDE THE WRITE.
--  One statement reads, decides and writes while holding the row lock.
--  Works at every isolation level. This is the preferred fix.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
UPDATE COURSE
   SET Enrolled = Enrolled + 1
 WHERE CourseID = 'CS410'
   AND Enrolled < Capacity;              -- the decision, inside the statement
SELECT ROW_COUNT() AS got_a_seat;        -- expect 1
-- A does not commit yet, so it still holds the row lock.

-- [B] step 2  — B runs the identical statement
START TRANSACTION;
UPDATE COURSE
   SET Enrolled = Enrolled + 1
 WHERE CourseID = 'CS410'
   AND Enrolled < Capacity;
-- B BLOCKS here, waiting for A's exclusive row lock.

-- [A] step 3
COMMIT;                                   -- releases the lock; Enrolled = 30

-- [B] step 4  — B wakes up and re-evaluates against the current row
SELECT ROW_COUNT() AS got_a_seat;        -- expect 0  <-- correctly refused
ROLLBACK;

-- [either session]
SELECT CourseID, Capacity, Enrolled FROM COURSE WHERE CourseID = 'CS410';
-- expect 30 / 30.  The last seat was sold exactly once.


-- ===========================================================================
--  DEMO 5 — FIX 2: LOCK THE ROW WHEN YOU READ IT (SELECT ... FOR UPDATE).
--  Use when the decision genuinely needs several rows or an application
--  round trip.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
START TRANSACTION;
SELECT Enrolled, Capacity FROM COURSE WHERE CourseID = 'CS410' FOR UPDATE;
-- expect 29 / 30, and A now holds an EXCLUSIVE lock until it commits.

-- [B] step 2
START TRANSACTION;
SELECT Enrolled, Capacity FROM COURSE WHERE CourseID = 'CS410' FOR UPDATE;
-- B BLOCKS. It cannot even read the row under this lock.

-- [A] step 3
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
COMMIT;

-- [B] step 4  — B's SELECT now returns, with the CURRENT value
-- expect 30 / 30, so B's application logic sees no free seat.
ROLLBACK;

-- Compare: FOR SHARE (older syntax: LOCK IN SHARE MODE) allows other readers
-- in but blocks writers. Try swapping it in and watch the difference.


-- ===========================================================================
--  DEMO 6 — PHANTOM ROW.  A row appears inside a range A already counted.
--  Run it at READ COMMITTED to see the phantom; InnoDB's REPEATABLE READ
--  suppresses it, which is stronger than the SQL standard requires.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
SELECT COUNT(*) AS n FROM STUDENT WHERE Credits >= 10;    -- expect 2

-- [B] step 2
START TRANSACTION;
INSERT INTO STUDENT VALUES ('S1004','Edsger', 18);        -- lands in the range
COMMIT;

-- [A] step 3  — identical query, same transaction
SELECT COUNT(*) AS n FROM STUDENT WHERE Credits >= 10;    -- expect 3  <-- PHANTOM
COMMIT;
-- No row A had read changed value. The population of the range changed.
-- Now repeat the whole demo with REPEATABLE READ at step 1 and watch A
-- keep returning 2: InnoDB's snapshot hides the new row entirely.


-- ===========================================================================
--  DEMO 7 — DEADLOCK, AND WHY IT IS AN ERROR CODE RATHER THAN A BUG.
--  Two transactions take the same two rows in opposite orders.
-- ===========================================================================

-- [A] step 1
CALL reset_demo();
SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ;
START TRANSACTION;
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';   -- A holds CS410

-- [B] step 2
START TRANSACTION;
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS452';   -- B holds CS452

-- [A] step 3
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS452';   -- A waits on B

-- [B] step 4  — closes the cycle
UPDATE COURSE SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
-- One of the two sessions now receives:
--   ERROR 1213 (40001): Deadlock found when trying to get lock;
--   try restarting transaction
-- InnoDB chose a victim (normally the transaction that had changed fewer
-- rows) and rolled it back ENTIRELY. The survivor is untouched and can commit.

-- [survivor]
COMMIT;
-- [victim]  — its transaction is already gone; the fix is to run it again
ROLLBACK;

-- Inspect the most recent deadlock the engine recorded:
SHOW ENGINE INNODB STATUS;      -- look for the LATEST DETECTED DEADLOCK section

-- The lesson: every write path needs a retry loop around the whole
-- transaction. Reducing the rate is a separate job — touch rows in a
-- consistent order (here, sort by CourseID) and this cycle cannot form.


-- ===========================================================================
--  DEMO 8 — ATOMICITY AND THE CONSTRAINT BACKSTOP.
--  First: a rollback undoes every statement, not just the failing one.
--  Then: a declared CHECK catches the overbooking that isolation missed.
-- ===========================================================================

-- [A] atomicity — all or nothing
CALL reset_demo();
START TRANSACTION;
INSERT INTO ENROLLED_IN VALUES ('S1002','CS410',NULL);
UPDATE COURSE  SET Enrolled = Enrolled + 1 WHERE CourseID = 'CS410';
UPDATE STUDENT SET Credits  = Credits  + 3 WHERE StudentID = 'S1002';
SELECT (SELECT Enrolled FROM COURSE WHERE CourseID='CS410')       AS enrolled_now,
       (SELECT COUNT(*) FROM ENROLLED_IN WHERE CourseID='CS410')  AS rows_now;
-- expect 30 and 1 — visible to A only
ROLLBACK;
SELECT (SELECT Enrolled FROM COURSE WHERE CourseID='CS410')       AS enrolled_now,
       (SELECT COUNT(*) FROM ENROLLED_IN WHERE CourseID='CS410')  AS rows_now;
-- expect 29 and 0 — all three statements undone together

-- [A] now declare the business rule and let the engine enforce it
ALTER TABLE COURSE
  ADD CONSTRAINT seats CHECK (Enrolled <= Capacity);
-- (Requires MySQL 8.0.16 or later for CHECK to be enforced.
--  Note that ALTER TABLE causes an implicit COMMIT — keep DDL out of
--  transactions you intend to roll back.)

CALL reset_demo();
START TRANSACTION;
UPDATE COURSE SET Enrolled = 30 WHERE CourseID = 'CS410';    -- fine: 30 <= 30
UPDATE COURSE SET Enrolled = 31 WHERE CourseID = 'CS410';    -- ERROR 3819
-- ERROR 3819 (HY000): Check constraint 'seats' is violated.
ROLLBACK;
SELECT Enrolled FROM COURSE WHERE CourseID = 'CS410';        -- expect 29

-- Re-run DEMO 3 now, with the constraint in place. A's step-4 UPDATE fails
-- instead of quietly writing 31: the isolation mistake is still there, and
-- the declared constraint turns a silent wrong answer into a loud error.
-- That is the design rule — declare every invariant you can express.


-- ===========================================================================
--  TEARDOWN (optional)
-- ===========================================================================
-- DROP DATABASE university_tx;
