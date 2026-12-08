/* =====================================================================
   Hospital Database v2 — redesigned from the patient journey
   Target: Azure SQL Database (also runs on SQL Server 2016+)

   Business rules (BR1..BR9) are defined in docs/01_business_process.md.
   Every rule is enforced below by a constraint, an index, or a procedure.

   How to run on Azure SQL Database:
   - Create the database in the Azure portal first.
   - Connect to THAT database (VS Code + MSSQL extension, or SSMS).
   - Run this whole script. No CREATE DATABASE / USE needed:
     Azure SQL Database does not let you switch databases with USE.
   - The script is safe to re-run: it drops everything first.

   Sections:
     0. Settings and clean up
     1. Helper function (hospital local time)
     2. Lookup tables
     3. Core tables
     4. Indexes (including rule-enforcing filtered unique indexes)
     5. Sample data
     6. Views (reporting)
     7. Stored procedures (operations with business rules)
   ===================================================================== */

/* ---------- 0. Settings and clean up ---------- */
-- Filtered indexes require these settings. VS Code / SSMS turn them on by default,
-- but sqlcmd does not, so we set them explicitly.
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

-- Drop in reverse dependency order: procedures and views first, then tables
-- that reference others, then the tables they reference.
DROP PROCEDURE IF EXISTS dbo.usp_AddDiagnosis;
DROP PROCEDURE IF EXISTS dbo.usp_DischargePatient;
DROP PROCEDURE IF EXISTS dbo.usp_TransferCareUnit;
DROP PROCEDURE IF EXISTS dbo.usp_StartIcuStay;
DROP PROCEDURE IF EXISTS dbo.usp_AdmitPatient;
DROP PROCEDURE IF EXISTS dbo.usp_GetPatientHistory;
DROP VIEW IF EXISTS dbo.vw_DiagnosisFrequency;
DROP VIEW IF EXISTS dbo.vw_Readmissions30Days;
DROP VIEW IF EXISTS dbo.vw_LengthOfStayByType;
DROP VIEW IF EXISTS dbo.vw_CurrentIcuOccupancy;
DROP VIEW IF EXISTS dbo.vw_PatientSummary;
DROP TABLE IF EXISTS dbo.ClinicalNote;
DROP TABLE IF EXISTS dbo.Diagnosis;
DROP TABLE IF EXISTS dbo.IcuStay;
DROP TABLE IF EXISTS dbo.Admission;
DROP TABLE IF EXISTS dbo.Patient;
DROP TABLE IF EXISTS dbo.Caregiver;
DROP TABLE IF EXISTS dbo.IcdCode;
DROP TABLE IF EXISTS dbo.CareUnit;
DROP FUNCTION IF EXISTS dbo.fn_HospitalNow;
GO

/* ---------- 1. Helper function ---------- */
-- Azure SQL Database always runs in UTC, so SYSDATETIME() returns UTC time.
-- All times in this database are Montréal local time (assumption A1),
-- so "now" must be converted. 'Eastern Standard Time' is the Windows
-- time zone name; it handles daylight saving automatically.
CREATE FUNCTION dbo.fn_HospitalNow()
RETURNS DATETIME2(0)
AS
BEGIN
    RETURN CAST(SYSDATETIMEOFFSET() AT TIME ZONE 'Eastern Standard Time' AS DATETIME2(0));
END;
GO

/* ---------- 2. Lookup tables ---------- */

-- ICU care units (MICU = medical ICU, SICU = surgical ICU, CCU = coronary care)
CREATE TABLE dbo.CareUnit (
    care_unit_code VARCHAR(10)  NOT NULL PRIMARY KEY,
    name           VARCHAR(100) NOT NULL
);

-- ICD-9 diagnosis codes assigned by medical coders
CREATE TABLE dbo.IcdCode (
    icd_code    VARCHAR(10)  NOT NULL PRIMARY KEY,
    description VARCHAR(500) NOT NULL
);

-- People who write clinical notes (nurses, physicians, radiologists...)
CREATE TABLE dbo.Caregiver (
    caregiver_id INT         NOT NULL PRIMARY KEY,
    role         VARCHAR(50) NOT NULL
);

/* ---------- 3. Core tables ---------- */

-- A person. Facts that do not change between hospital visits.
CREATE TABLE dbo.Patient (
    patient_id    INT     NOT NULL PRIMARY KEY,
    date_of_birth DATE    NOT NULL,
    sex           CHAR(1) NOT NULL CHECK (sex IN ('M', 'F')),
    date_of_death DATE    NULL,  -- NULL = alive (replaces a separate life_status flag)
    CONSTRAINT CK_Patient_Death CHECK (date_of_death IS NULL OR date_of_death >= date_of_birth)
);

-- One hospital visit. Insurance lives here, not on Patient,
-- because a patient's coverage can differ from one visit to the next.
-- IDENTITY: the database generates the ID, so two clerks can never pick the same one.
CREATE TABLE dbo.Admission (
    admission_id        INT IDENTITY(5001, 1) NOT NULL PRIMARY KEY,
    patient_id          INT          NOT NULL
        CONSTRAINT FK_Admission_Patient REFERENCES dbo.Patient(patient_id),
    admission_type      VARCHAR(20)  NOT NULL
        CHECK (admission_type IN ('EMERGENCY', 'ELECTIVE', 'URGENT', 'NEWBORN')),
    admit_time          DATETIME2(0) NOT NULL,
    discharge_time      DATETIME2(0) NULL,  -- NULL = still in hospital
    admission_location  VARCHAR(50)  NULL,
    discharge_location  VARCHAR(50)  NULL,
    insurance           VARCHAR(25)  NULL,
    -- Free-text reason written at the front desk on arrival.
    -- NOT the same as the coded Diagnosis rows, which coders add later.
    admitting_diagnosis VARCHAR(300) NULL,
    died_in_hospital    BIT          NOT NULL DEFAULT 0,
    CONSTRAINT CK_Admission_Times CHECK (discharge_time IS NULL OR discharge_time >= admit_time)  -- BR5
);

-- A stay in the ICU during an admission. patient_id is NOT stored:
-- it is reachable through admission_id, so it cannot drift out of sync.
-- first_care_unit = where the stay started; last_care_unit = current unit
-- while the stay is open, final unit once it is closed.
CREATE TABLE dbo.IcuStay (
    icu_stay_id     INT IDENTITY(9001, 1) NOT NULL PRIMARY KEY,
    admission_id    INT          NOT NULL
        CONSTRAINT FK_IcuStay_Admission REFERENCES dbo.Admission(admission_id),
    first_care_unit VARCHAR(10)  NOT NULL
        CONSTRAINT FK_IcuStay_FirstUnit REFERENCES dbo.CareUnit(care_unit_code),
    last_care_unit  VARCHAR(10)  NOT NULL
        CONSTRAINT FK_IcuStay_LastUnit REFERENCES dbo.CareUnit(care_unit_code),
    in_time         DATETIME2(0) NOT NULL,
    out_time        DATETIME2(0) NULL,  -- NULL = currently in the ICU
    CONSTRAINT CK_IcuStay_Times CHECK (out_time IS NULL OR out_time >= in_time)
);

-- Coded diagnoses for an admission, in priority order (1 = primary).
-- Composite key: the same admission cannot have two diagnoses at the same priority.
CREATE TABLE dbo.Diagnosis (
    admission_id INT         NOT NULL
        CONSTRAINT FK_Diagnosis_Admission REFERENCES dbo.Admission(admission_id),
    seq_num      INT         NOT NULL CHECK (seq_num >= 1),
    icd_code     VARCHAR(10) NOT NULL
        CONSTRAINT FK_Diagnosis_Icd REFERENCES dbo.IcdCode(icd_code),
    CONSTRAINT PK_Diagnosis PRIMARY KEY (admission_id, seq_num),
    CONSTRAINT UQ_Diagnosis_Code UNIQUE (admission_id, icd_code)  -- BR8: no duplicate codes
);

-- Clinical notes. patient_id IS stored here on purpose (BR9):
-- some notes (e.g. outpatient radiology) are not tied to any admission,
-- so admission_id is optional but the patient is always known.
CREATE TABLE dbo.ClinicalNote (
    note_id      INT IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    patient_id   INT           NOT NULL
        CONSTRAINT FK_Note_Patient REFERENCES dbo.Patient(patient_id),
    admission_id INT           NULL
        CONSTRAINT FK_Note_Admission REFERENCES dbo.Admission(admission_id),
    caregiver_id INT           NULL
        CONSTRAINT FK_Note_Caregiver REFERENCES dbo.Caregiver(caregiver_id),
    category     VARCHAR(50)   NOT NULL,  -- 'Discharge summary', 'Radiology', 'ECG', ...
    chart_time   DATETIME2(0)  NOT NULL,
    note_text    NVARCHAR(MAX) NOT NULL,  -- NVARCHAR(MAX), not the deprecated TEXT type
    is_error     BIT           NOT NULL DEFAULT 0
);
GO

/* ---------- 4. Indexes ---------- */

-- Indexes on foreign keys and common filters (SQL Server does not create these automatically).
CREATE INDEX IX_Admission_Patient    ON dbo.Admission(patient_id, admit_time);
CREATE INDEX IX_IcuStay_Admission    ON dbo.IcuStay(admission_id);
CREATE INDEX IX_Diagnosis_Icd        ON dbo.Diagnosis(icd_code);
CREATE INDEX IX_Note_Admission       ON dbo.ClinicalNote(admission_id);
CREATE INDEX IX_Note_PatientCategory ON dbo.ClinicalNote(patient_id, category);

-- Rule-enforcing FILTERED UNIQUE indexes: uniqueness only among rows matching WHERE.
-- BR1: at most one OPEN admission per patient (discharged admissions are unlimited).
CREATE UNIQUE INDEX UX_Admission_OneOpenPerPatient
    ON dbo.Admission(patient_id) WHERE discharge_time IS NULL;
-- BR3: at most one OPEN ICU stay per admission.
CREATE UNIQUE INDEX UX_IcuStay_OneOpenPerAdmission
    ON dbo.IcuStay(admission_id) WHERE out_time IS NULL;
GO

/* ---------- 5. Sample data (small, fictional) ---------- */
INSERT INTO dbo.CareUnit (care_unit_code, name) VALUES
    ('MICU', 'Medical ICU'),
    ('SICU', 'Surgical ICU'),
    ('CCU',  'Coronary Care Unit');

INSERT INTO dbo.IcdCode (icd_code, description) VALUES
    ('4019',  'Unspecified essential hypertension'),
    ('42731', 'Atrial fibrillation'),
    ('486',   'Pneumonia, organism unspecified'),
    ('4280',  'Congestive heart failure, unspecified');

INSERT INTO dbo.Caregiver (caregiver_id, role) VALUES
    (1, 'Physician'),
    (2, 'Nurse'),
    (3, 'Radiologist');

INSERT INTO dbo.Patient (patient_id, date_of_birth, sex, date_of_death) VALUES
    (101, '1950-03-14', 'M', NULL),
    (102, '1972-11-02', 'F', NULL),
    (103, '1945-07-21', 'F', '2024-02-10'),
    (104, '1960-09-30', 'M', NULL);

-- admission_id is generated: rows below become 5001..5006 in this order.
INSERT INTO dbo.Admission
    (patient_id, admission_type, admit_time, discharge_time,
     admission_location, discharge_location, insurance, admitting_diagnosis, died_in_hospital)
VALUES
    (101, 'EMERGENCY', '2024-01-05 08:30', '2024-01-12 14:00', 'EMERGENCY ROOM',     'HOME',         'Private',  'SHORTNESS OF BREATH', 0),  -- 5001
    (101, 'ELECTIVE',  '2024-06-01 07:00', '2024-06-03 11:00', 'PHYSICIAN REFERRAL', 'HOME',         'Medicare', 'KNEE REPLACEMENT',    0),  -- 5002
    (102, 'URGENT',    '2024-03-10 22:15', NULL,               'TRANSFER FROM HOSP', NULL,           'Private',  'CHEST PAIN',          0),  -- 5003 (still in hospital)
    (103, 'EMERGENCY', '2024-02-01 03:40', '2024-02-10 09:00', 'EMERGENCY ROOM',     'DEAD/EXPIRED', 'Medicare', 'PNEUMONIA',           1),  -- 5004
    (104, 'EMERGENCY', '2024-04-01 11:00', '2024-04-05 10:00', 'EMERGENCY ROOM',     'HOME',         'Medicaid', 'HEART FAILURE',       0),  -- 5005
    (104, 'EMERGENCY', '2024-04-20 19:30', '2024-04-25 12:00', 'EMERGENCY ROOM',     'HOME',         'Medicaid', 'HEART FAILURE',       0);  -- 5006 (readmitted after 15 days)

-- icu_stay_id is generated: 9001..9003.
INSERT INTO dbo.IcuStay (admission_id, first_care_unit, last_care_unit, in_time, out_time) VALUES
    (5001, 'MICU', 'MICU', '2024-01-05 10:00', '2024-01-08 09:00'),
    (5003, 'CCU',  'CCU',  '2024-03-11 01:00', NULL),                -- still in the ICU
    (5004, 'MICU', 'SICU', '2024-02-01 06:00', '2024-02-10 08:30');

INSERT INTO dbo.Diagnosis (admission_id, seq_num, icd_code) VALUES
    (5001, 1, '486'),
    (5001, 2, '4019'),
    (5003, 1, '42731'),
    (5004, 1, '486'),
    (5004, 2, '42731'),
    (5005, 1, '4280'),
    (5006, 1, '4280'),
    (5006, 2, '4019');

INSERT INTO dbo.ClinicalNote
    (patient_id, admission_id, caregiver_id, category, chart_time, note_text, is_error)
VALUES
    (101, 5001, 3, 'Radiology',         '2024-01-05 09:15', N'Chest X-ray: right lower lobe opacity.', 0),
    (101, 5001, 1, 'Discharge summary', '2024-01-12 13:30', N'Pneumonia treated with antibiotics. Stable for discharge.', 0),
    (102, 5003, 2, 'Nursing',           '2024-03-11 02:00', N'Patient settled in CCU. Monitoring rhythm.', 0),
    (102, NULL, 3, 'Radiology',         '2023-12-01 10:00', N'Outpatient chest X-ray: no acute findings.', 0);  -- BR9: no admission
GO

/* ---------- 6. Views (reporting: answer recurring questions directly) ---------- */

-- "How many visits, ICU stays and coded diagnoses does each patient have?"
-- Each count is pre-aggregated in its own subquery. Joining all three
-- one-to-many tables first and then counting would multiply rows.
CREATE VIEW dbo.vw_PatientSummary AS
SELECT
    p.patient_id,
    p.sex,
    p.date_of_birth,
    COALESCE(a.admissions, 0) AS admissions,
    COALESCE(i.icu_stays,  0) AS icu_stays,
    COALESCE(d.diagnoses,  0) AS diagnoses
FROM dbo.Patient AS p
LEFT JOIN (SELECT patient_id, COUNT(*) AS admissions
           FROM dbo.Admission GROUP BY patient_id) AS a
       ON a.patient_id = p.patient_id
LEFT JOIN (SELECT ad.patient_id, COUNT(*) AS icu_stays
           FROM dbo.IcuStay AS s
           JOIN dbo.Admission AS ad ON ad.admission_id = s.admission_id
           GROUP BY ad.patient_id) AS i
       ON i.patient_id = p.patient_id
LEFT JOIN (SELECT ad.patient_id, COUNT(*) AS diagnoses
           FROM dbo.Diagnosis AS dg
           JOIN dbo.Admission AS ad ON ad.admission_id = dg.admission_id
           GROUP BY ad.patient_id) AS d
       ON d.patient_id = p.patient_id;
GO

-- US-6: "Who is in the ICU right now, in which unit, and for how long?"
-- The question an ICU nurse manager asks every shift.
CREATE VIEW dbo.vw_CurrentIcuOccupancy AS
SELECT
    s.icu_stay_id,
    a.patient_id,
    s.admission_id,
    s.last_care_unit                                AS current_unit,
    cu.name                                         AS current_unit_name,
    s.in_time,
    DATEDIFF(HOUR, s.in_time, dbo.fn_HospitalNow()) AS hours_in_icu
FROM dbo.IcuStay   AS s
JOIN dbo.Admission AS a  ON a.admission_id    = s.admission_id
JOIN dbo.CareUnit  AS cu ON cu.care_unit_code = s.last_care_unit
WHERE s.out_time IS NULL;
GO

-- US-7: "How long do patients stay, by admission type?" (discharged stays only)
-- DATEDIFF in hours, then / 24.0 (not 24) to keep decimals.
CREATE VIEW dbo.vw_LengthOfStayByType AS
SELECT
    admission_type,
    COUNT(*) AS discharged_admissions,
    CAST(AVG(DATEDIFF(HOUR, admit_time, discharge_time) / 24.0) AS DECIMAL(6, 1)) AS avg_los_days
FROM dbo.Admission
WHERE discharge_time IS NOT NULL
GROUP BY admission_type;
GO

-- US-7: "Which patients came back within 30 days of being discharged?"
-- LEAD() is a window function: for each admission, it looks at the
-- patient's NEXT admission (ordered by time) without a self-join.
-- Patients who died in hospital cannot be readmitted, so they are excluded.
CREATE VIEW dbo.vw_Readmissions30Days AS
WITH ordered AS (
    SELECT
        patient_id,
        admission_id,
        discharge_time,
        died_in_hospital,
        LEAD(admission_id) OVER (PARTITION BY patient_id ORDER BY admit_time) AS next_admission_id,
        LEAD(admit_time)   OVER (PARTITION BY patient_id ORDER BY admit_time) AS next_admit_time
    FROM dbo.Admission
)
SELECT
    patient_id,
    admission_id                                   AS index_admission_id,
    discharge_time,
    next_admission_id                              AS readmission_id,
    next_admit_time                                AS readmit_time,
    DATEDIFF(DAY, discharge_time, next_admit_time) AS days_to_readmission
FROM ordered
WHERE discharge_time IS NOT NULL
  AND died_in_hospital = 0
  AND next_admit_time IS NOT NULL
  AND DATEDIFF(DAY, discharge_time, next_admit_time) <= 30;
GO

-- US-7: "What are the most common diagnoses, and how often are they the primary one?"
-- No ORDER BY inside a view (SQL Server does not guarantee it); sort when querying.
CREATE VIEW dbo.vw_DiagnosisFrequency AS
SELECT
    c.icd_code,
    c.description,
    COUNT(*)                                     AS admissions_coded,
    SUM(CASE WHEN d.seq_num = 1 THEN 1 ELSE 0 END) AS times_primary
FROM dbo.Diagnosis AS d
JOIN dbo.IcdCode   AS c ON c.icd_code = d.icd_code
GROUP BY c.icd_code, c.description;
GO

/* ---------- 7. Stored procedures (operations with business rules) ----------

   Pattern used by every write procedure:
     SET XACT_ABORT ON      -> any run-time error dooms the transaction
     BEGIN TRY / BEGIN TRAN -> all steps succeed together...
     COMMIT
     BEGIN CATCH            -> ...or nothing changes: roll back, re-throw
   Business-rule errors use numbers >= 50000 so callers can tell them apart
   from system errors. Full list in docs/02_data_model.md.
   --------------------------------------------------------------------- */

-- Read: full history for one patient (three result sets).
CREATE PROCEDURE dbo.usp_GetPatientHistory
    @PatientId INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT admission_id, admission_type, admit_time, discharge_time,
           insurance, admitting_diagnosis, died_in_hospital
    FROM dbo.Admission
    WHERE patient_id = @PatientId
    ORDER BY admit_time;

    SELECT s.icu_stay_id, s.admission_id, s.first_care_unit, s.last_care_unit,
           s.in_time, s.out_time
    FROM dbo.IcuStay   AS s
    JOIN dbo.Admission AS a ON a.admission_id = s.admission_id
    WHERE a.patient_id = @PatientId
    ORDER BY s.in_time;

    SELECT dg.admission_id, dg.seq_num, dg.icd_code, c.description
    FROM dbo.Diagnosis AS dg
    JOIN dbo.Admission AS a ON a.admission_id = dg.admission_id
    JOIN dbo.IcdCode   AS c ON c.icd_code     = dg.icd_code
    WHERE a.patient_id = @PatientId
    ORDER BY dg.admission_id, dg.seq_num;
END;
GO

-- US-1 Admit a patient (BR1, BR2). Returns the new admission_id.
CREATE PROCEDURE dbo.usp_AdmitPatient
    @PatientId          INT,
    @AdmissionType      VARCHAR(20),
    @AdmitTime          DATETIME2(0) = NULL,  -- NULL = now
    @AdmissionLocation  VARCHAR(50)  = NULL,
    @Insurance          VARCHAR(25)  = NULL,
    @AdmittingDiagnosis VARCHAR(300) = NULL,
    @NewAdmissionId     INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIME2(0) = dbo.fn_HospitalNow();
    SET @AdmitTime = COALESCE(@AdmitTime, @Now);

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @DateOfDeath DATE, @Exists BIT = 0;
        SELECT @Exists = 1, @DateOfDeath = date_of_death
        FROM dbo.Patient
        WHERE patient_id = @PatientId;

        IF @Exists = 0
            THROW 50010, 'Patient not found.', 1;
        IF @DateOfDeath IS NOT NULL
            THROW 50011, 'Patient is recorded as deceased and cannot be admitted.', 1;
        IF @AdmitTime > @Now
            THROW 50013, 'Admission time cannot be in the future.', 1;

        -- BR1. UPDLOCK + HOLDLOCK keep the "no open admission" check true until
        -- we insert, so two clerks cannot admit the same patient at the same time.
        -- The filtered unique index UX_Admission_OneOpenPerPatient is the final safety net.
        IF EXISTS (SELECT 1 FROM dbo.Admission WITH (UPDLOCK, HOLDLOCK)
                   WHERE patient_id = @PatientId AND discharge_time IS NULL)
            THROW 50012, 'Patient already has an open admission.', 1;

        INSERT INTO dbo.Admission
            (patient_id, admission_type, admit_time, admission_location, insurance, admitting_diagnosis)
        VALUES
            (@PatientId, @AdmissionType, @AdmitTime, @AdmissionLocation, @Insurance, @AdmittingDiagnosis);

        SET @NewAdmissionId = SCOPE_IDENTITY();  -- the ID generated by THIS insert

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;  -- re-raise the original error to the caller
    END CATCH
END;
GO

-- US-2 Send a patient to the ICU (BR3). Returns the new icu_stay_id.
CREATE PROCEDURE dbo.usp_StartIcuStay
    @AdmissionId   INT,
    @CareUnit      VARCHAR(10),
    @InTime        DATETIME2(0) = NULL,  -- NULL = now
    @NewIcuStayId  INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @InTime = COALESCE(@InTime, dbo.fn_HospitalNow());

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @AdmitTime DATETIME2(0), @DischargeTime DATETIME2(0);
        SELECT @AdmitTime = admit_time, @DischargeTime = discharge_time
        FROM dbo.Admission WITH (UPDLOCK, HOLDLOCK)
        WHERE admission_id = @AdmissionId;

        IF @AdmitTime IS NULL
            THROW 50020, 'Admission not found.', 1;
        IF @DischargeTime IS NOT NULL
            THROW 50021, 'Admission is already discharged.', 1;
        IF @InTime < @AdmitTime
            THROW 50022, 'ICU stay cannot start before the admission.', 1;
        IF NOT EXISTS (SELECT 1 FROM dbo.CareUnit WHERE care_unit_code = @CareUnit)
            THROW 50024, 'Unknown care unit.', 1;
        IF EXISTS (SELECT 1 FROM dbo.IcuStay WITH (UPDLOCK, HOLDLOCK)
                   WHERE admission_id = @AdmissionId AND out_time IS NULL)
            THROW 50023, 'Patient is already in an ICU unit.', 1;

        INSERT INTO dbo.IcuStay (admission_id, first_care_unit, last_care_unit, in_time)
        VALUES (@AdmissionId, @CareUnit, @CareUnit, @InTime);

        SET @NewIcuStayId = SCOPE_IDENTITY();

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- US-3 Move between ICU units (BR4).
CREATE PROCEDURE dbo.usp_TransferCareUnit
    @AdmissionId INT,
    @ToCareUnit  VARCHAR(10)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @IcuStayId INT, @CurrentUnit VARCHAR(10);
        SELECT @IcuStayId = icu_stay_id, @CurrentUnit = last_care_unit
        FROM dbo.IcuStay WITH (UPDLOCK, HOLDLOCK)
        WHERE admission_id = @AdmissionId AND out_time IS NULL;

        IF @IcuStayId IS NULL
            THROW 50030, 'Patient is not currently in an ICU unit.', 1;
        IF NOT EXISTS (SELECT 1 FROM dbo.CareUnit WHERE care_unit_code = @ToCareUnit)
            THROW 50024, 'Unknown care unit.', 1;
        IF @ToCareUnit = @CurrentUnit
            THROW 50031, 'Patient is already in that unit.', 1;

        UPDATE dbo.IcuStay
        SET last_care_unit = @ToCareUnit
        WHERE icu_stay_id = @IcuStayId;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- US-4 Discharge a patient (BR5, BR6, BR7). All steps succeed together or none do.
CREATE PROCEDURE dbo.usp_DischargePatient
    @AdmissionId       INT,
    @DischargeTime     DATETIME2(0) = NULL,  -- NULL = now
    @DischargeLocation VARCHAR(50),
    @DiedInHospital    BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @DischargeTime = COALESCE(@DischargeTime, dbo.fn_HospitalNow());

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @PatientId INT, @AdmitTime DATETIME2(0), @CurrentDischarge DATETIME2(0);
        SELECT @PatientId = patient_id, @AdmitTime = admit_time, @CurrentDischarge = discharge_time
        FROM dbo.Admission WITH (UPDLOCK, HOLDLOCK)  -- lock the row: no concurrent discharge
        WHERE admission_id = @AdmissionId;

        IF @AdmitTime IS NULL
            THROW 50001, 'Admission not found.', 1;
        IF @CurrentDischarge IS NOT NULL
            THROW 50002, 'Patient is already discharged.', 1;
        IF @DischargeTime < @AdmitTime
            THROW 50003, 'Discharge time cannot be before admission time.', 1;
        IF EXISTS (SELECT 1 FROM dbo.IcuStay
                   WHERE admission_id = @AdmissionId AND out_time IS NULL AND in_time > @DischargeTime)
            THROW 50004, 'Discharge time cannot be before the current ICU stay began.', 1;

        -- BR6: close any open ICU stay at the same time
        UPDATE dbo.IcuStay
        SET out_time = @DischargeTime
        WHERE admission_id = @AdmissionId
          AND out_time IS NULL;

        UPDATE dbo.Admission
        SET discharge_time     = @DischargeTime,
            discharge_location = CASE WHEN @DiedInHospital = 1 THEN 'DEAD/EXPIRED' ELSE @DischargeLocation END,
            died_in_hospital   = @DiedInHospital
        WHERE admission_id = @AdmissionId;

        -- BR7: record the death on the patient too, in the same transaction
        IF @DiedInHospital = 1
            UPDATE dbo.Patient
            SET date_of_death = CAST(@DischargeTime AS DATE)
            WHERE patient_id = @PatientId;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- US-5 Code a diagnosis (BR8). The next priority number is assigned automatically.
CREATE PROCEDURE dbo.usp_AddDiagnosis
    @AdmissionId INT,
    @IcdCode     VARCHAR(10),
    @SeqNum      INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        IF NOT EXISTS (SELECT 1 FROM dbo.Admission WHERE admission_id = @AdmissionId)
            THROW 50040, 'Admission not found.', 1;
        IF NOT EXISTS (SELECT 1 FROM dbo.IcdCode WHERE icd_code = @IcdCode)
            THROW 50041, 'Unknown ICD code.', 1;
        IF EXISTS (SELECT 1 FROM dbo.Diagnosis WHERE admission_id = @AdmissionId AND icd_code = @IcdCode)
            THROW 50042, 'This code is already recorded for the admission.', 1;

        -- Lock this admission's diagnosis rows while reading MAX, so two coders
        -- working on the same admission cannot both get the same number.
        SELECT @SeqNum = COALESCE(MAX(seq_num), 0) + 1
        FROM dbo.Diagnosis WITH (UPDLOCK, HOLDLOCK)
        WHERE admission_id = @AdmissionId;

        INSERT INTO dbo.Diagnosis (admission_id, seq_num, icd_code)
        VALUES (@AdmissionId, @SeqNum, @IcdCode);

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

/* ---------- Quick look after setup ---------- */
SELECT * FROM dbo.vw_PatientSummary ORDER BY patient_id;
SELECT * FROM dbo.vw_CurrentIcuOccupancy;  -- expect patient 102 in CCU
