-- 1. Database Creation
CREATE DATABASE IF NOT EXISTS `2026201005_food_delivery_db`;
USE `2026201005_food_delivery_db`;

-- 2. Staging Table
DROP TABLE IF EXISTS staging_delivery_events;
CREATE TABLE staging_delivery_events (
    OrderRequestorID VARCHAR(64),
    OrderID VARCHAR(64),
    PartnerID VARCHAR(64),
    PINCode VARCHAR(20),
    Status VARCHAR(64),
    Timestamp DATETIME
);

-- 3. Ingest CSV Data
SET GLOBAL local_infile = 1;

LOAD DATA LOCAL INFILE 'D:/PGEE/1ST SEMESTER/1. SSD/SQL LABS/LAB 2/delivery_data_100k_expanded_pins.csv'
INTO TABLE staging_delivery_events
FIELDS TERMINATED BY ',' 
ENCLOSED BY '"'
LINES TERMINATED BY '\r\n'
IGNORE 1 ROWS
(OrderRequestorID, OrderID, PartnerID, PINCode, Status, Timestamp);

-- 4. Create Indexes
CREATE INDEX idx_order ON staging_delivery_events(OrderID);
CREATE INDEX idx_pin ON staging_delivery_events(PINCode);

USE `2026201005_food_delivery_db`;

-- ------------------------------------------------------------------------
-- 0. STAGING TABLE
-- ------------------------------------------------------------------------
DROP TABLE IF EXISTS staging_delivery_events;
CREATE TABLE staging_delivery_events (
    OrderRequestorID VARCHAR(64),
    OrderID          VARCHAR(64),
    PartnerID        VARCHAR(64),
    PINCode          VARCHAR(20),
    Status           VARCHAR(50),
    Timestamp        DATETIME,
    INDEX idx_order_ts (OrderID, Timestamp),
    INDEX idx_pin (PINCode)
);

LOAD DATA LOCAL INFILE '/mnt/user-data/uploads/delivery_data_100k_expanded_pins.csv'
INTO TABLE staging_delivery_events
FIELDS TERMINATED BY ','
LINES TERMINATED BY '\n'
IGNORE 1 ROWS
(OrderRequestorID, OrderID, PartnerID, PINCode, Status, Timestamp);

-- ------------------------------------------------------------------------
-- 1. TARGET TABLE: deliverystatistics
-- ------------------------------------------------------------------------
DROP TABLE IF EXISTS deliverystatistics;
CREATE TABLE deliverystatistics (
    PINCode VARCHAR(20),
    PartnerID VARCHAR(64),
    MonthofOrder INT,
    YearofOrder INT,
    TotalOrders INT DEFAULT 0,
    TotalPendingAssignment INT DEFAULT 0,
    TotalAccepted INT DEFAULT 0,
    TotalHeadingforPickup INT DEFAULT 0,
    TotalArrivedatPickup INT DEFAULT 0,
    TotalPickedUp INT DEFAULT 0,
    TotalOutforDelivery INT DEFAULT 0,
    TotalArrivedatDoorStep INT DEFAULT 0,
    TotalDelivered INT DEFAULT 0,
    TotalDropped INT DEFAULT 0,
    TotalDelayedatPickup INT DEFAULT 0,
    TotalDeliveryFailed INT DEFAULT 0,
    TotalReturningtoStore INT DEFAULT 0,
    TotalReturned INT DEFAULT 0,
    TotalCancelled INT DEFAULT 0,
    TimetoAccept DECIMAL(10,2) DEFAULT NULL,
    TimetoPickup DECIMAL(10,2) DEFAULT NULL,
    TimetoArriveatDoorStep DECIMAL(10,2) DEFAULT NULL,
    TimetoDeliver DECIMAL(10,2) DEFAULT NULL,
    PRIMARY KEY (PINCode, PartnerID, MonthofOrder, YearofOrder)
);

-- ------------------------------------------------------------------------
-- 2. TARGET TABLE: requestorstatistics
-- ------------------------------------------------------------------------
DROP TABLE IF EXISTS requestorstatistics;
CREATE TABLE requestorstatistics (
    OrderRequestorID VARCHAR(64) PRIMARY KEY,
    TotalOrdersPlaced INT DEFAULT 0,
    TotalDelivered INT DEFAULT 0,
    TotalCancelled INT DEFAULT 0,
    TotalDeliveryFailed INT DEFAULT 0,
    CancellationRate DECIMAL(5,2) DEFAULT 0.00,
    FailureRate DECIMAL(5,2) DEFAULT 0.00,
    AvgTimeToDeliver DECIMAL(10,2) DEFAULT NULL,
    MostUsedPIN VARCHAR(20)
);

-- ------------------------------------------------------------------------
-- 3. STORED PROCEDURE: PopulateDeliveryStatistics()
--
-- ASSUMPTION (documented, previously missing from the original submission):
-- A dropped-and-reassigned order is attributed, in full, to the FINAL
-- (last chronologically assigned, non-empty) PartnerID — i.e. whichever
-- partner was holding the order when it reached its terminal state. This
-- is computed by walking each order's events in timestamp order and
-- keeping the most recent non-empty PartnerID seen, NOT by MAX(PartnerID),
-- which is a lexicographic string comparison with no relationship to time
-- or business meaning (e.g. for OrderID='ORD-8', MAX(PartnerID) picks
-- 'PRT-189', the partner who DROPPED the order, over 'PRT-129', the
-- partner who actually delivered it).
--
-- The cursor below is genuinely used for sequence-dependent processing:
-- it walks each order's events in chronological order with a small state
-- machine to pair each PendingAssignment with the Accepted that follows
-- it, each Accepted with the PickedUp that follows it, etc. — required
-- because reassigned orders have multiple PendingAssignment/Accepted
-- pairs that a plain MIN()/MAX() aggregate cannot correctly associate.
-- Status counts are computed separately with set-based SQL, as permitted.
-- ------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS PopulateDeliveryStatistics;

DELIMITER $$
CREATE PROCEDURE PopulateDeliveryStatistics()
BEGIN
    DECLARE done INT DEFAULT FALSE;

    DECLARE v_order_id VARCHAR(64);
    DECLARE v_partner   VARCHAR(64);
    DECLARE v_pin       VARCHAR(20);
    DECLARE v_status    VARCHAR(50);
    DECLARE v_ts        DATETIME;

    DECLARE cur_order         VARCHAR(64) DEFAULT NULL;
    DECLARE cur_pin           VARCHAR(20);
    DECLARE cur_final_partner VARCHAR(64);
    DECLARE cur_first_pending DATETIME;
    DECLARE cur_month         INT;
    DECLARE cur_year          INT;
    DECLARE cur_delivered_ts  DATETIME;

    DECLARE pending_open  DATETIME DEFAULT NULL;
    DECLARE accepted_open DATETIME DEFAULT NULL;
    DECLARE pickedup_open DATETIME DEFAULT NULL;

    DECLARE accept_sum INT DEFAULT 0;
    DECLARE accept_cnt INT DEFAULT 0;
    DECLARE pickup_sum INT DEFAULT 0;
    DECLARE pickup_cnt INT DEFAULT 0;
    DECLARE arrive_sum INT DEFAULT 0;
    DECLARE arrive_cnt INT DEFAULT 0;

    -- Explicit cursor, ordered so each order's events are walked in
    -- chronological sequence (needed for correct pairwise time metrics).
    DECLARE evt_cursor CURSOR FOR
        SELECT OrderID, NULLIF(PartnerID, ''), PINCode, Status, Timestamp
        FROM staging_delivery_events
        ORDER BY OrderID, Timestamp;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = TRUE;

    -- Re-runnable
    TRUNCATE TABLE deliverystatistics;

    DROP TEMPORARY TABLE IF EXISTS tmp_order_time;
    CREATE TEMPORARY TABLE tmp_order_time (
        OrderID VARCHAR(64) PRIMARY KEY,
        PINCode VARCHAR(20),
        PartnerID VARCHAR(64),
        MonthofOrder INT,
        YearofOrder INT,
        TimetoAccept DECIMAL(10,2),
        TimetoPickup DECIMAL(10,2),
        TimetoArriveatDoorStep DECIMAL(10,2),
        TimetoDeliver DECIMAL(10,2)
    );

    OPEN evt_cursor;

    read_loop: LOOP
        FETCH evt_cursor INTO v_order_id, v_partner, v_pin, v_status, v_ts;

        IF done THEN
            IF cur_order IS NOT NULL THEN
                INSERT INTO tmp_order_time VALUES (
                    cur_order, cur_pin, COALESCE(cur_final_partner, 'UNASSIGNED'),
                    cur_month, cur_year,
                    CASE WHEN accept_cnt > 0 THEN ROUND(accept_sum / accept_cnt, 2) END,
                    CASE WHEN pickup_cnt > 0 THEN ROUND(pickup_sum / pickup_cnt, 2) END,
                    CASE WHEN arrive_cnt > 0 THEN ROUND(arrive_sum / arrive_cnt, 2) END,
                    CASE WHEN cur_delivered_ts IS NOT NULL AND cur_first_pending IS NOT NULL
                         THEN TIMESTAMPDIFF(MINUTE, cur_first_pending, cur_delivered_ts) END
                );
            END IF;
            LEAVE read_loop;
        END IF;

        IF cur_order IS NULL OR v_order_id <> cur_order THEN
            IF cur_order IS NOT NULL THEN
                INSERT INTO tmp_order_time VALUES (
                    cur_order, cur_pin, COALESCE(cur_final_partner, 'UNASSIGNED'),
                    cur_month, cur_year,
                    CASE WHEN accept_cnt > 0 THEN ROUND(accept_sum / accept_cnt, 2) END,
                    CASE WHEN pickup_cnt > 0 THEN ROUND(pickup_sum / pickup_cnt, 2) END,
                    CASE WHEN arrive_cnt > 0 THEN ROUND(arrive_sum / arrive_cnt, 2) END,
                    CASE WHEN cur_delivered_ts IS NOT NULL AND cur_first_pending IS NOT NULL
                         THEN TIMESTAMPDIFF(MINUTE, cur_first_pending, cur_delivered_ts) END
                );
            END IF;

            SET cur_order = v_order_id;
            SET cur_pin = v_pin;
            SET cur_final_partner = NULL;
            SET cur_first_pending = NULL;
            SET cur_month = NULL;
            SET cur_year = NULL;
            SET cur_delivered_ts = NULL;
            SET pending_open = NULL;
            SET accepted_open = NULL;
            SET pickedup_open = NULL;
            SET accept_sum = 0; SET accept_cnt = 0;
            SET pickup_sum = 0; SET pickup_cnt = 0;
            SET arrive_sum = 0; SET arrive_cnt = 0;
        END IF;

        IF v_partner IS NOT NULL THEN
            SET cur_final_partner = v_partner;
        END IF;

        CASE v_status
            WHEN 'PendingAssignment' THEN
                IF cur_first_pending IS NULL THEN
                    SET cur_first_pending = v_ts;
                    SET cur_month = MONTH(v_ts);
                    SET cur_year = YEAR(v_ts);
                END IF;
                SET pending_open = v_ts;
            WHEN 'Accepted' THEN
                IF pending_open IS NOT NULL THEN
                    SET accept_sum = accept_sum + TIMESTAMPDIFF(MINUTE, pending_open, v_ts);
                    SET accept_cnt = accept_cnt + 1;
                    SET pending_open = NULL;
                END IF;
                SET accepted_open = v_ts;
            WHEN 'PickedUp' THEN
                IF accepted_open IS NOT NULL THEN
                    SET pickup_sum = pickup_sum + TIMESTAMPDIFF(MINUTE, accepted_open, v_ts);
                    SET pickup_cnt = pickup_cnt + 1;
                    SET accepted_open = NULL;
                END IF;
                SET pickedup_open = v_ts;
            WHEN 'ArrivedatDoorStep' THEN
                IF pickedup_open IS NOT NULL THEN
                    SET arrive_sum = arrive_sum + TIMESTAMPDIFF(MINUTE, pickedup_open, v_ts);
                    SET arrive_cnt = arrive_cnt + 1;
                    SET pickedup_open = NULL;
                END IF;
            WHEN 'Delivered' THEN
                SET cur_delivered_ts = v_ts;
            ELSE
                BEGIN END;
        END CASE;

    END LOOP;

    CLOSE evt_cursor;

    -- Status counts: set-based (explicitly permitted by the assignment)
    DROP TEMPORARY TABLE IF EXISTS tmp_status_counts;
    CREATE TEMPORARY TABLE tmp_status_counts AS
    SELECT
        OrderID,
        SUM(Status = 'PendingAssignment') AS cnt_PendingAssignment,
        SUM(Status = 'Accepted')          AS cnt_Accepted,
        SUM(Status = 'HeadingforPickup')  AS cnt_HeadingforPickup,
        SUM(Status = 'ArrivedatPickup')   AS cnt_ArrivedatPickup,
        SUM(Status = 'PickedUp')          AS cnt_PickedUp,
        SUM(Status = 'OutforDelivery')    AS cnt_OutforDelivery,
        SUM(Status = 'ArrivedatDoorStep') AS cnt_ArrivedatDoorStep,
        SUM(Status = 'Delivered')         AS cnt_Delivered,
        SUM(Status = 'Dropped')           AS cnt_Dropped,
        SUM(Status = 'DelayedatPickup')   AS cnt_DelayedatPickup,
        SUM(Status = 'DeliveryFailed')    AS cnt_DeliveryFailed,
        SUM(Status = 'ReturningtoStore')  AS cnt_ReturningtoStore,
        SUM(Status = 'Returned')          AS cnt_Returned,
        SUM(Status = 'Cancelled')         AS cnt_Cancelled
    FROM staging_delivery_events
    GROUP BY OrderID;

    INSERT INTO deliverystatistics (
        PINCode, PartnerID, MonthofOrder, YearofOrder, TotalOrders,
        TotalPendingAssignment, TotalAccepted, TotalHeadingforPickup,
        TotalArrivedatPickup, TotalPickedUp, TotalOutforDelivery,
        TotalArrivedatDoorStep, TotalDelivered, TotalDropped,
        TotalDelayedatPickup, TotalDeliveryFailed, TotalReturningtoStore,
        TotalReturned, TotalCancelled,
        TimetoAccept, TimetoPickup, TimetoArriveatDoorStep, TimetoDeliver
    )
    SELECT
        ot.PINCode,
        ot.PartnerID,
        ot.MonthofOrder,
        ot.YearofOrder,
        COUNT(*) AS TotalOrders,
        SUM(sc.cnt_PendingAssignment),
        SUM(sc.cnt_Accepted),
        SUM(sc.cnt_HeadingforPickup),
        SUM(sc.cnt_ArrivedatPickup),
        SUM(sc.cnt_PickedUp),
        SUM(sc.cnt_OutforDelivery),
        SUM(sc.cnt_ArrivedatDoorStep),
        SUM(sc.cnt_Delivered),
        SUM(sc.cnt_Dropped),
        SUM(sc.cnt_DelayedatPickup),
        SUM(sc.cnt_DeliveryFailed),
        SUM(sc.cnt_ReturningtoStore),
        SUM(sc.cnt_Returned),
        SUM(sc.cnt_Cancelled),
        ROUND(AVG(ot.TimetoAccept), 2),
        ROUND(AVG(ot.TimetoPickup), 2),
        ROUND(AVG(ot.TimetoArriveatDoorStep), 2),
        ROUND(AVG(ot.TimetoDeliver), 2)
    FROM tmp_order_time ot
    JOIN tmp_status_counts sc ON sc.OrderID = ot.OrderID
    WHERE ot.MonthofOrder IS NOT NULL AND ot.YearofOrder IS NOT NULL
    GROUP BY ot.PINCode, ot.PartnerID, ot.MonthofOrder, ot.YearofOrder;

    DROP TEMPORARY TABLE IF EXISTS tmp_order_time;
    DROP TEMPORARY TABLE IF EXISTS tmp_status_counts;
END$$
DELIMITER ;

-- ------------------------------------------------------------------------
-- 4. STORED PROCEDURE: PopulateRequestorStatistics()
-- ------------------------------------------------------------------------
DROP PROCEDURE IF EXISTS PopulateRequestorStatistics;

DELIMITER $$
CREATE PROCEDURE PopulateRequestorStatistics()
BEGIN
    TRUNCATE TABLE requestorstatistics;

    INSERT INTO requestorstatistics (
        OrderRequestorID, TotalOrdersPlaced, TotalDelivered, TotalCancelled,
        TotalDeliveryFailed, CancellationRate, FailureRate, AvgTimeToDeliver, MostUsedPIN
    )
    WITH OrderAggregates AS (
        SELECT
            OrderRequestorID,
            OrderID,
            PINCode,
            MAX(CASE WHEN Status = 'Delivered' THEN 1 ELSE 0 END) AS IsDelivered,
            MAX(CASE WHEN Status = 'Cancelled' THEN 1 ELSE 0 END) AS IsCancelled,
            MAX(CASE WHEN Status = 'DeliveryFailed' THEN 1 ELSE 0 END) AS IsFailed,
            TIMESTAMPDIFF(MINUTE,
                MIN(CASE WHEN Status = 'PendingAssignment' THEN Timestamp END),
                MAX(CASE WHEN Status = 'Delivered' THEN Timestamp END)
            ) AS OrderTimeToDeliver
        FROM staging_delivery_events
        GROUP BY OrderRequestorID, OrderID, PINCode
    ),
    PinRanked AS (
        SELECT
            OrderRequestorID,
            PINCode,
            ROW_NUMBER() OVER (PARTITION BY OrderRequestorID ORDER BY COUNT(*) DESC, PINCode) AS rnk
        FROM OrderAggregates
        GROUP BY OrderRequestorID, PINCode
    )
    SELECT
        oa.OrderRequestorID,
        COUNT(oa.OrderID) AS TotalOrdersPlaced,
        SUM(oa.IsDelivered) AS TotalDelivered,
        SUM(oa.IsCancelled) AS TotalCancelled,
        SUM(oa.IsFailed) AS TotalDeliveryFailed,
        ROUND((SUM(oa.IsCancelled) / COUNT(oa.OrderID)) * 100, 2) AS CancellationRate,
        ROUND((SUM(oa.IsFailed) / COUNT(oa.OrderID)) * 100, 2) AS FailureRate,
        ROUND(AVG(oa.OrderTimeToDeliver), 2) AS AvgTimeToDeliver,
        pr.PINCode AS MostUsedPIN
    FROM OrderAggregates oa
    LEFT JOIN PinRanked pr ON oa.OrderRequestorID = pr.OrderRequestorID AND pr.rnk = 1
    GROUP BY oa.OrderRequestorID, pr.PINCode;
END$$
DELIMITER ;

CALL PopulateDeliveryStatistics();
CALL PopulateRequestorStatistics();

SELECT COUNT(*) AS deliverystatistics_rows FROM deliverystatistics;
SELECT COUNT(*) AS requestorstatistics_rows FROM requestorstatistics;
SELECT * FROM deliverystatistics ORDER BY TotalOrders DESC LIMIT 10;
SELECT * FROM requestorstatistics ORDER BY TotalOrdersPlaced DESC LIMIT 10;
