-- =======================================================================
-- Oracle SP Architecture POC — Mastercard Engineering
-- File: oracle_stored_procedures.sql
-- Author: Senior Engineer, Mastercard Technology
-- Description: Full Oracle Object Types + Stored Procedure implementation
--              demonstrating the architecture that achieved 75% performance
--              improvement across 3 production systems serving ~1M users.
-- =======================================================================


-- -----------------------------------------------------------------------
-- SECTION 1: ORACLE OBJECT TYPES (Structured I/O)
-- -----------------------------------------------------------------------

-- INPUT Object Type
CREATE OR REPLACE TYPE TRANSACTION_REQUEST_T AS OBJECT (
    transaction_id      VARCHAR2(36),
    account_id          NUMBER(18),
    merchant_id         VARCHAR2(20),
    amount              NUMBER(15,2),
    currency_code       CHAR(3),
    txn_timestamp       TIMESTAMP,
    channel_type        VARCHAR2(20),   -- ONLINE/POS/ATM/CONTACTLESS
    country_code        CHAR(2),
    device_fingerprint  VARCHAR2(64),
    caller_system       VARCHAR2(30)
)
NOT FINAL;
/

-- Batch collection type
CREATE OR REPLACE TYPE TRANSACTION_REQUEST_TBL
    AS TABLE OF TRANSACTION_REQUEST_T;
/

-- OUTPUT Object Type
CREATE OR REPLACE TYPE TRANSACTION_RESULT_T AS OBJECT (
    status_code         VARCHAR2(10),   -- APPROVED/DECLINED/PENDING
    decision_code       VARCHAR2(6),
    decline_reason      VARCHAR2(200),
    fraud_score         NUMBER(5,2),
    risk_band           VARCHAR2(10),   -- LOW/MEDIUM/HIGH/CRITICAL
    velocity_flag       CHAR(1),        -- Y/N
    available_balance   NUMBER(15,2),
    daily_spent         NUMBER(15,2),
    remaining_limit     NUMBER(15,2),
    processing_node     VARCHAR2(30),
    processed_ts        TIMESTAMP,
    exec_time_ms        NUMBER(10)
)
NOT FINAL;
/

-- Batch result collection type
CREATE OR REPLACE TYPE TRANSACTION_RESULT_TBL
    AS TABLE OF TRANSACTION_RESULT_T;
/

-- Account summary type (reusable nested type)
CREATE OR REPLACE TYPE ACCOUNT_SUMMARY_T AS OBJECT (
    account_id       NUMBER(18),
    account_status   VARCHAR2(10),
    daily_limit      NUMBER(15,2),
    daily_spent      NUMBER(15,2),
    credit_score     NUMBER(5),
    risk_class       VARCHAR2(10)
)
NOT FINAL;
/


-- -----------------------------------------------------------------------
-- SECTION 2: SUPPORT TABLES (for POC demonstration)
-- -----------------------------------------------------------------------

CREATE TABLE ACCOUNTS (
    account_id        NUMBER(18)    PRIMARY KEY,
    acct_status       VARCHAR2(10)  DEFAULT 'ACTIVE',
    daily_txn_limit   NUMBER(15,2)  DEFAULT 5000,
    credit_score      NUMBER(5),
    risk_class        VARCHAR2(10),
    created_date      DATE          DEFAULT SYSDATE,
    last_updated      TIMESTAMP     DEFAULT SYSTIMESTAMP
);

CREATE TABLE TRANSACTIONS (
    transaction_id   VARCHAR2(36)  PRIMARY KEY,
    account_id       NUMBER(18)    REFERENCES ACCOUNTS(account_id),
    merchant_id      VARCHAR2(20),
    txn_amount       NUMBER(15,2),
    currency_code    CHAR(3),
    status_code      VARCHAR2(10),
    fraud_score      NUMBER(5,2),
    channel_type     VARCHAR2(20),
    txn_date         DATE          DEFAULT SYSDATE,
    created_ts       TIMESTAMP     DEFAULT SYSTIMESTAMP
);

CREATE TABLE AUDIT_LOG (
    log_id           NUMBER         GENERATED ALWAYS AS IDENTITY,
    transaction_id   VARCHAR2(36),
    account_id       NUMBER(18),
    action_type      VARCHAR2(30),
    status_code      VARCHAR2(10),
    fraud_score      NUMBER(5,2),
    exec_time_ms     NUMBER(10),
    logged_ts        TIMESTAMP     DEFAULT SYSTIMESTAMP,
    processing_node  VARCHAR2(30)
);

-- Seed test data
INSERT INTO ACCOUNTS VALUES (1001, 'ACTIVE',   5000, 750, 'LOW',    SYSDATE, SYSTIMESTAMP);
INSERT INTO ACCOUNTS VALUES (1002, 'ACTIVE',   2000, 620, 'MEDIUM', SYSDATE, SYSTIMESTAMP);
INSERT INTO ACCOUNTS VALUES (1003, 'SUSPENDED', 1000, 480, 'HIGH',  SYSDATE, SYSTIMESTAMP);
INSERT INTO ACCOUNTS VALUES (1004, 'ACTIVE',  10000, 800, 'LOW',    SYSDATE, SYSTIMESTAMP);
COMMIT;


-- -----------------------------------------------------------------------
-- SECTION 3: FRAUD SCORING PACKAGE
-- -----------------------------------------------------------------------

CREATE OR REPLACE PACKAGE PKG_FRAUD_ENGINE AS

    FUNCTION SCORE_TRANSACTION(
        p_account_id  IN NUMBER,
        p_merchant_id IN VARCHAR2,
        p_amount      IN NUMBER,
        p_channel     IN VARCHAR2,
        p_country     IN CHAR,
        p_device_fp   IN VARCHAR2
    ) RETURN NUMBER;

END PKG_FRAUD_ENGINE;
/

CREATE OR REPLACE PACKAGE BODY PKG_FRAUD_ENGINE AS

    FUNCTION SCORE_TRANSACTION(
        p_account_id  IN NUMBER,
        p_merchant_id IN VARCHAR2,
        p_amount      IN NUMBER,
        p_channel     IN VARCHAR2,
        p_country     IN CHAR,
        p_device_fp   IN VARCHAR2
    ) RETURN NUMBER IS
        v_score         NUMBER := 0;
        v_txn_count_1h  NUMBER := 0;
        v_avg_amount    NUMBER := 0;
        v_acct_country  CHAR(2);
    BEGIN
        -- Rule 1: High-velocity in last 1 hour
        SELECT COUNT(*)
          INTO v_txn_count_1h
          FROM TRANSACTIONS
         WHERE account_id = p_account_id
           AND created_ts >= SYSTIMESTAMP - INTERVAL '1' HOUR;

        IF v_txn_count_1h > 5 THEN
            v_score := v_score + 25; -- velocity spike
        ELSIF v_txn_count_1h > 2 THEN
            v_score := v_score + 10;
        END IF;

        -- Rule 2: Amount deviation from historical average
        SELECT NVL(AVG(txn_amount), p_amount)
          INTO v_avg_amount
          FROM TRANSACTIONS
         WHERE account_id = p_account_id
           AND status_code = 'APPROVED';

        IF p_amount > v_avg_amount * 3 THEN
            v_score := v_score + 30;
        ELSIF p_amount > v_avg_amount * 2 THEN
            v_score := v_score + 15;
        END IF;

        -- Rule 3: Channel risk weights
        v_score := v_score + CASE p_channel
            WHEN 'ONLINE'      THEN 10
            WHEN 'ATM'         THEN 5
            WHEN 'POS'         THEN 2
            WHEN 'CONTACTLESS' THEN 3
            ELSE 10
        END;

        -- Rule 4: Unknown device fingerprint
        IF p_device_fp IS NULL OR LENGTH(p_device_fp) < 10 THEN
            v_score := v_score + 20;
        END IF;

        -- Cap at 100
        RETURN LEAST(v_score, 100);

    EXCEPTION
        WHEN OTHERS THEN
            RETURN 50; -- default medium risk on error
    END SCORE_TRANSACTION;

END PKG_FRAUD_ENGINE;
/


-- -----------------------------------------------------------------------
-- SECTION 4: AUDIT PACKAGE
-- -----------------------------------------------------------------------

CREATE OR REPLACE PACKAGE PKG_AUDIT AS

    PROCEDURE LOG_TRANSACTION(
        p_request IN TRANSACTION_REQUEST_T,
        p_result  IN TRANSACTION_RESULT_T
    );

    PROCEDURE LOG_FRAUD_ALERT(
        p_txn_id     IN VARCHAR2,
        p_score      IN NUMBER
    );

END PKG_AUDIT;
/

CREATE OR REPLACE PACKAGE BODY PKG_AUDIT AS

    PROCEDURE LOG_TRANSACTION(
        p_request IN TRANSACTION_REQUEST_T,
        p_result  IN TRANSACTION_RESULT_T
    ) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        INSERT INTO AUDIT_LOG (
            transaction_id, account_id, action_type,
            status_code, fraud_score, exec_time_ms,
            processing_node
        ) VALUES (
            p_request.transaction_id,
            p_request.account_id,
            'TRANSACTION_' || p_result.status_code,
            p_result.status_code,
            p_result.fraud_score,
            p_result.exec_time_ms,
            p_result.processing_node
        );
        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN NULL; -- audit should never block main flow
    END LOG_TRANSACTION;

    PROCEDURE LOG_FRAUD_ALERT(
        p_txn_id IN VARCHAR2,
        p_score  IN NUMBER
    ) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        INSERT INTO AUDIT_LOG (transaction_id, action_type, fraud_score)
        VALUES (p_txn_id, 'FRAUD_ALERT', p_score);
        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN NULL;
    END LOG_FRAUD_ALERT;

END PKG_AUDIT;
/


-- -----------------------------------------------------------------------
-- SECTION 5: MAIN TRANSACTION ENGINE PACKAGE
-- The core architecture decision — all business logic in Oracle
-- -----------------------------------------------------------------------

CREATE OR REPLACE PACKAGE PKG_TRANSACTION_ENGINE AS

    -- Single-transaction processing (primary entry point from Java)
    PROCEDURE PROCESS_TRANSACTION(
        p_request   IN  TRANSACTION_REQUEST_T,
        p_result    OUT TRANSACTION_RESULT_T,
        p_err_code  OUT VARCHAR2,
        p_err_msg   OUT VARCHAR2
    );

    -- Batch processing using collection types
    PROCEDURE PROCESS_BATCH(
        p_requests  IN  TRANSACTION_REQUEST_TBL,
        p_results   OUT TRANSACTION_RESULT_TBL,
        p_err_code  OUT VARCHAR2,
        p_err_msg   OUT VARCHAR2
    );

    -- Account summary (used by multiple products)
    PROCEDURE GET_ACCOUNT_SUMMARY(
        p_account_id IN  NUMBER,
        p_summary    OUT ACCOUNT_SUMMARY_T,
        p_err_code   OUT VARCHAR2,
        p_err_msg    OUT VARCHAR2
    );

    -- Internal helper
    FUNCTION GET_MS_ELAPSED(p_start IN TIMESTAMP) RETURN NUMBER;

END PKG_TRANSACTION_ENGINE;
/

CREATE OR REPLACE PACKAGE BODY PKG_TRANSACTION_ENGINE AS

    -- ----------------------------------------------------------------
    -- Helper: elapsed time in milliseconds
    -- ----------------------------------------------------------------
    FUNCTION GET_MS_ELAPSED(p_start IN TIMESTAMP) RETURN NUMBER IS
    BEGIN
        RETURN ROUND(
            (SYSTIMESTAMP - p_start) DAY(9) TO SECOND(6) * 86400000
        );
    END GET_MS_ELAPSED;


    -- ----------------------------------------------------------------
    -- PRIMARY PROCEDURE: Single transaction processing
    -- ONE call from Java replaces 8-15 DB roundtrips
    -- ----------------------------------------------------------------
    PROCEDURE PROCESS_TRANSACTION(
        p_request   IN  TRANSACTION_REQUEST_T,
        p_result    OUT TRANSACTION_RESULT_T,
        p_err_code  OUT VARCHAR2,
        p_err_msg   OUT VARCHAR2
    ) IS
        v_acct_status   VARCHAR2(10);
        v_daily_limit   NUMBER(15,2);
        v_daily_spent   NUMBER(15,2);
        v_avail_bal     NUMBER(15,2);
        v_fraud_score   NUMBER(5,2);
        v_start_ts      TIMESTAMP := SYSTIMESTAMP;
    BEGIN
        p_err_code := '00';
        p_err_msg  := NULL;

        -- ----------------------------------------------------------
        -- Step 1: Fetch & validate account (no Java roundtrip needed)
        -- ----------------------------------------------------------
        SELECT acct_status, daily_txn_limit
          INTO v_acct_status, v_daily_limit
          FROM ACCOUNTS
         WHERE account_id = p_request.account_id;

        IF v_acct_status != 'ACTIVE' THEN
            p_result := TRANSACTION_RESULT_T(
                'DECLINED', 'D0001',
                'Account is not active. Status: ' || v_acct_status,
                0, 'N/A', 'N', 0, 0, 0,
                SYS_CONTEXT('USERENV','SERVER_HOST'),
                SYSTIMESTAMP, GET_MS_ELAPSED(v_start_ts)
            );
            RETURN;
        END IF;

        -- ----------------------------------------------------------
        -- Step 2: Velocity / daily limit check
        -- ----------------------------------------------------------
        SELECT NVL(SUM(txn_amount), 0)
          INTO v_daily_spent
          FROM TRANSACTIONS
         WHERE account_id = p_request.account_id
           AND status_code = 'APPROVED'
           AND txn_date >= TRUNC(SYSDATE);

        IF (v_daily_spent + p_request.amount) > v_daily_limit THEN
            p_result := TRANSACTION_RESULT_T(
                'DECLINED', 'D0005',
                'Daily transaction limit exceeded. Spent: ' ||
                    TO_CHAR(v_daily_spent,'FM99999990.00') ||
                    ' + ' || TO_CHAR(p_request.amount,'FM99999990.00') ||
                    ' > Limit: ' || TO_CHAR(v_daily_limit,'FM99999990.00'),
                0, 'LOW', 'Y',
                v_daily_limit - v_daily_spent,
                v_daily_spent,
                v_daily_limit - v_daily_spent,
                SYS_CONTEXT('USERENV','SERVER_HOST'),
                SYSTIMESTAMP, GET_MS_ELAPSED(v_start_ts)
            );
            RETURN;
        END IF;

        -- ----------------------------------------------------------
        -- Step 3: Fraud scoring (in-process Oracle call)
        -- ----------------------------------------------------------
        v_fraud_score := PKG_FRAUD_ENGINE.SCORE_TRANSACTION(
            p_account_id  => p_request.account_id,
            p_merchant_id => p_request.merchant_id,
            p_amount      => p_request.amount,
            p_channel     => p_request.channel_type,
            p_country     => p_request.country_code,
            p_device_fp   => p_request.device_fingerprint
        );

        IF v_fraud_score > 85 THEN
            PKG_AUDIT.LOG_FRAUD_ALERT(p_request.transaction_id, v_fraud_score);
            p_result := TRANSACTION_RESULT_T(
                'DECLINED', 'D0099',
                'Transaction flagged — high fraud risk score: ' ||
                    TO_CHAR(v_fraud_score,'FM999.00'),
                v_fraud_score, 'CRITICAL', 'Y',
                v_daily_limit - v_daily_spent,
                v_daily_spent,
                v_daily_limit - v_daily_spent,
                SYS_CONTEXT('USERENV','SERVER_HOST'),
                SYSTIMESTAMP, GET_MS_ELAPSED(v_start_ts)
            );
            RETURN;
        END IF;

        -- ----------------------------------------------------------
        -- Step 4: Approve & persist transaction record
        -- ----------------------------------------------------------
        INSERT INTO TRANSACTIONS (
            transaction_id, account_id, merchant_id,
            txn_amount, currency_code, status_code,
            fraud_score, channel_type, txn_date
        ) VALUES (
            p_request.transaction_id,
            p_request.account_id,
            p_request.merchant_id,
            p_request.amount,
            p_request.currency_code,
            'APPROVED',
            v_fraud_score,
            p_request.channel_type,
            SYSDATE
        );

        -- ----------------------------------------------------------
        -- Step 5: Build structured output (TRANSACTION_RESULT_T)
        -- ----------------------------------------------------------
        v_avail_bal := v_daily_limit - v_daily_spent - p_request.amount;

        p_result := TRANSACTION_RESULT_T(
            'APPROVED',
            'A0000',
            NULL,
            v_fraud_score,
            CASE
                WHEN v_fraud_score < 30 THEN 'LOW'
                WHEN v_fraud_score < 60 THEN 'MEDIUM'
                ELSE 'HIGH'
            END,
            'N',
            v_avail_bal,
            v_daily_spent + p_request.amount,
            v_avail_bal,
            SYS_CONTEXT('USERENV','SERVER_HOST'),
            SYSTIMESTAMP,
            GET_MS_ELAPSED(v_start_ts)
        );

        -- Audit log (autonomous transaction — non-blocking)
        PKG_AUDIT.LOG_TRANSACTION(p_request, p_result);

        COMMIT;

    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            ROLLBACK;
            p_err_code := 'ERR_01';
            p_err_msg  := 'Account not found: ' || p_request.account_id;
        WHEN OTHERS THEN
            ROLLBACK;
            p_err_code := 'ERR_99';
            p_err_msg  := 'Unexpected error: ' || SQLERRM;
    END PROCESS_TRANSACTION;


    -- ----------------------------------------------------------------
    -- BATCH PROCEDURE: Process multiple transactions in one call
    -- Further reduces roundtrips for bulk scenarios
    -- ----------------------------------------------------------------
    PROCEDURE PROCESS_BATCH(
        p_requests  IN  TRANSACTION_REQUEST_TBL,
        p_results   OUT TRANSACTION_RESULT_TBL,
        p_err_code  OUT VARCHAR2,
        p_err_msg   OUT VARCHAR2
    ) IS
        v_result   TRANSACTION_RESULT_T;
        v_ec       VARCHAR2(10);
        v_em       VARCHAR2(500);
    BEGIN
        p_err_code := '00';
        p_results  := TRANSACTION_RESULT_TBL();
        p_results.EXTEND(p_requests.COUNT);

        FOR i IN 1 .. p_requests.COUNT LOOP
            PROCESS_TRANSACTION(p_requests(i), v_result, v_ec, v_em);
            p_results(i) := v_result;
        END LOOP;

    EXCEPTION
        WHEN OTHERS THEN
            p_err_code := 'ERR_BATCH';
            p_err_msg  := SQLERRM;
    END PROCESS_BATCH;


    -- ----------------------------------------------------------------
    -- ACCOUNT SUMMARY: Shared lookup used by multiple products
    -- ----------------------------------------------------------------
    PROCEDURE GET_ACCOUNT_SUMMARY(
        p_account_id IN  NUMBER,
        p_summary    OUT ACCOUNT_SUMMARY_T,
        p_err_code   OUT VARCHAR2,
        p_err_msg    OUT VARCHAR2
    ) IS
        v_status  VARCHAR2(10);
        v_limit   NUMBER(15,2);
        v_spent   NUMBER(15,2);
        v_score   NUMBER(5);
        v_risk    VARCHAR2(10);
    BEGIN
        p_err_code := '00';

        SELECT acct_status, daily_txn_limit, credit_score, risk_class
          INTO v_status, v_limit, v_score, v_risk
          FROM ACCOUNTS
         WHERE account_id = p_account_id;

        SELECT NVL(SUM(txn_amount), 0)
          INTO v_spent
          FROM TRANSACTIONS
         WHERE account_id = p_account_id
           AND status_code = 'APPROVED'
           AND txn_date >= TRUNC(SYSDATE);

        p_summary := ACCOUNT_SUMMARY_T(
            p_account_id, v_status, v_limit, v_spent, v_score, v_risk
        );

    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            p_err_code := 'ERR_01';
            p_err_msg  := 'Account not found';
        WHEN OTHERS THEN
            p_err_code := 'ERR_99';
            p_err_msg  := SQLERRM;
    END GET_ACCOUNT_SUMMARY;

END PKG_TRANSACTION_ENGINE;
/


-- -----------------------------------------------------------------------
-- SECTION 6: TEST / VERIFICATION SCRIPT
-- -----------------------------------------------------------------------

DECLARE
    v_request   TRANSACTION_REQUEST_T;
    v_result    TRANSACTION_RESULT_T;
    v_err_code  VARCHAR2(10);
    v_err_msg   VARCHAR2(500);
BEGIN
    -- Build structured input
    v_request := TRANSACTION_REQUEST_T(
        'TXN-' || SYS_GUID(),  -- transaction_id
        1001,                   -- account_id (ACTIVE)
        'MERCH-AMZN-001',       -- merchant_id
        250.00,                 -- amount
        'USD',                  -- currency_code
        SYSTIMESTAMP,           -- txn_timestamp
        'ONLINE',               -- channel_type
        'US',                   -- country_code
        'fp_abc123def456',      -- device_fingerprint
        'PAYMENT-SVC'           -- caller_system
    );

    -- Single call to Oracle — all logic executes in-process
    PKG_TRANSACTION_ENGINE.PROCESS_TRANSACTION(
        p_request  => v_request,
        p_result   => v_result,
        p_err_code => v_err_code,
        p_err_msg  => v_err_msg
    );

    -- Output result
    DBMS_OUTPUT.PUT_LINE('=== TRANSACTION RESULT ===');
    DBMS_OUTPUT.PUT_LINE('Status:      ' || v_result.status_code);
    DBMS_OUTPUT.PUT_LINE('Decision:    ' || v_result.decision_code);
    DBMS_OUTPUT.PUT_LINE('Fraud Score: ' || v_result.fraud_score);
    DBMS_OUTPUT.PUT_LINE('Risk Band:   ' || v_result.risk_band);
    DBMS_OUTPUT.PUT_LINE('Avail Bal:   ' || v_result.available_balance);
    DBMS_OUTPUT.PUT_LINE('Exec Time:   ' || v_result.exec_time_ms || 'ms');
    DBMS_OUTPUT.PUT_LINE('Node:        ' || v_result.processing_node);
    DBMS_OUTPUT.PUT_LINE('Error Code:  ' || v_err_code);
END;
/
