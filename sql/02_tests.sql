/* =====================================================================
   Hospital Database v2 — business rule tests

   Run this AFTER 01_create_database.sql, on freshly loaded data.
   It changes data, so to run it again: re-run 01_create_database.sql first.

   Each test either:
     - expects success and checks the result, or
     - expects a specific business-rule error number (500xx).
   The last result set lists every test with PASS / FAIL.
   Everything is one batch (no GO) because @Results is a table variable.
   ===================================================================== */
SET NOCOUNT ON;

DECLARE @Results TABLE (
    test_id     VARCHAR(5),
    description VARCHAR(120),
    result      VARCHAR(4),
    detail      NVARCHAR(400)
);

DECLARE @Now       DATETIME2(0) = dbo.fn_HospitalNow();
DECLARE @T0        DATETIME2(0) = DATEADD(DAY, -3, @Now);  -- test admission time, 3 days ago
DECLARE @AdmId     INT, @IcuId INT, @Seq1 INT, @Seq2 INT, @AdmId104 INT;
DECLARE @Count     INT, @Unit VARCHAR(10), @OutTime DATETIME2(0), @DischTime DATETIME2(0), @Dod DATE;

/* ---------- Reporting views on the sample data ---------- */

-- T01: ICU board shows exactly one patient (102 in CCU)
SELECT @Count = COUNT(*) FROM dbo.vw_CurrentIcuOccupancy WHERE patient_id = 102 AND current_unit = 'CCU';
INSERT @Results SELECT 'T01', 'ICU occupancy shows patient 102 in CCU',
    IIF(@Count = 1 AND (SELECT COUNT(*) FROM dbo.vw_CurrentIcuOccupancy) = 1, 'PASS', 'FAIL'), NULL;

-- T02: readmission view finds patient 104 back after 15 days
SELECT @Count = COUNT(*) FROM dbo.vw_Readmissions30Days
WHERE patient_id = 104 AND index_admission_id = 5005 AND readmission_id = 5006 AND days_to_readmission = 15;
INSERT @Results SELECT 'T02', 'Readmission within 30 days detected for patient 104',
    IIF(@Count = 1 AND (SELECT COUNT(*) FROM dbo.vw_Readmissions30Days) = 1, 'PASS', 'FAIL'), NULL;

-- T03: patient summary counts are not multiplied by joins (101: 2 admissions, 1 ICU stay, 2 diagnoses)
SELECT @Count = COUNT(*) FROM dbo.vw_PatientSummary
WHERE patient_id = 101 AND admissions = 2 AND icu_stays = 1 AND diagnoses = 2;
INSERT @Results SELECT 'T03', 'Patient summary counts are correct for patient 101',
    IIF(@Count = 1, 'PASS', 'FAIL'), NULL;

/* ---------- BR1 / BR2: admitting ---------- */

-- T04: cannot admit a patient who already has an open admission (102)
BEGIN TRY
    EXEC dbo.usp_AdmitPatient @PatientId = 102, @AdmissionType = 'EMERGENCY', @NewAdmissionId = @AdmId OUTPUT;
    INSERT @Results SELECT 'T04', 'BR1: second open admission is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T04', 'BR1: second open admission is refused',
        IIF(ERROR_NUMBER() = 50012, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T05: cannot admit a deceased patient (103)
BEGIN TRY
    EXEC dbo.usp_AdmitPatient @PatientId = 103, @AdmissionType = 'EMERGENCY', @NewAdmissionId = @AdmId OUTPUT;
    INSERT @Results SELECT 'T05', 'BR2: deceased patient cannot be admitted', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T05', 'BR2: deceased patient cannot be admitted',
        IIF(ERROR_NUMBER() = 50011, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T06: unknown patient
BEGIN TRY
    EXEC dbo.usp_AdmitPatient @PatientId = 999, @AdmissionType = 'EMERGENCY', @NewAdmissionId = @AdmId OUTPUT;
    INSERT @Results SELECT 'T06', 'Unknown patient is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T06', 'Unknown patient is refused',
        IIF(ERROR_NUMBER() = 50010, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T07: admission time in the future
BEGIN TRY
    DECLARE @Tomorrow DATETIME2(0) = DATEADD(DAY, 1, @Now);
    EXEC dbo.usp_AdmitPatient @PatientId = 101, @AdmissionType = 'ELECTIVE',
         @AdmitTime = @Tomorrow, @NewAdmissionId = @AdmId OUTPUT;
    INSERT @Results SELECT 'T07', 'BR2: future admission time is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T07', 'BR2: future admission time is refused',
        IIF(ERROR_NUMBER() = 50013, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T08: database safety net. Even a direct INSERT that bypasses the procedure
-- cannot create a second open admission: the filtered unique index rejects it (error 2601).
BEGIN TRY
    INSERT INTO dbo.Admission (patient_id, admission_type, admit_time)
    VALUES (102, 'EMERGENCY', @Now);
    INSERT @Results SELECT 'T08', 'BR1: filtered unique index blocks direct insert', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T08', 'BR1: filtered unique index blocks direct insert',
        IIF(ERROR_NUMBER() = 2601, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T09: happy path, admit patient 101 three days ago
BEGIN TRY
    EXEC dbo.usp_AdmitPatient @PatientId = 101, @AdmissionType = 'EMERGENCY', @AdmitTime = @T0,
         @AdmissionLocation = 'EMERGENCY ROOM', @Insurance = 'Private',
         @AdmittingDiagnosis = 'FEVER', @NewAdmissionId = @AdmId OUTPUT;
    INSERT @Results SELECT 'T09', 'US-1: patient 101 is admitted',
        IIF(EXISTS (SELECT 1 FROM dbo.Admission WHERE admission_id = @AdmId AND discharge_time IS NULL), 'PASS', 'FAIL'),
        CONCAT('New admission_id = ', @AdmId);
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T09', 'US-1: patient 101 is admitted', 'FAIL',
        CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

/* ---------- BR3 / BR4: ICU ---------- */

-- T10: ICU stay cannot start before the admission
BEGIN TRY
    DECLARE @BeforeAdmit DATETIME2(0) = DATEADD(HOUR, -1, @T0);
    EXEC dbo.usp_StartIcuStay @AdmissionId = @AdmId, @CareUnit = 'MICU',
         @InTime = @BeforeAdmit, @NewIcuStayId = @IcuId OUTPUT;
    INSERT @Results SELECT 'T10', 'BR3: ICU before admission is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T10', 'BR3: ICU before admission is refused',
        IIF(ERROR_NUMBER() = 50022, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T11: happy path, send to MICU two hours after admission
BEGIN TRY
    DECLARE @IcuIn DATETIME2(0) = DATEADD(HOUR, 2, @T0);
    EXEC dbo.usp_StartIcuStay @AdmissionId = @AdmId, @CareUnit = 'MICU',
         @InTime = @IcuIn, @NewIcuStayId = @IcuId OUTPUT;
    INSERT @Results SELECT 'T11', 'US-2: patient appears on ICU board in MICU',
        IIF(EXISTS (SELECT 1 FROM dbo.vw_CurrentIcuOccupancy WHERE admission_id = @AdmId AND current_unit = 'MICU'), 'PASS', 'FAIL'),
        CONCAT('New icu_stay_id = ', @IcuId);
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T11', 'US-2: patient appears on ICU board in MICU', 'FAIL',
        CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T12: cannot start a second ICU stay while one is open
BEGIN TRY
    EXEC dbo.usp_StartIcuStay @AdmissionId = @AdmId, @CareUnit = 'SICU', @NewIcuStayId = @IcuId OUTPUT;
    INSERT @Results SELECT 'T12', 'BR3: second open ICU stay is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T12', 'BR3: second open ICU stay is refused',
        IIF(ERROR_NUMBER() = 50023, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T13: transfer MICU -> SICU updates the board
BEGIN TRY
    EXEC dbo.usp_TransferCareUnit @AdmissionId = @AdmId, @ToCareUnit = 'SICU';
    SELECT @Unit = current_unit FROM dbo.vw_CurrentIcuOccupancy WHERE admission_id = @AdmId;
    INSERT @Results SELECT 'T13', 'US-3: transfer to SICU shows on ICU board',
        IIF(@Unit = 'SICU', 'PASS', 'FAIL'), CONCAT('current_unit = ', @Unit);
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T13', 'US-3: transfer to SICU shows on ICU board', 'FAIL',
        CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T14: transfer to the unit the patient is already in
BEGIN TRY
    EXEC dbo.usp_TransferCareUnit @AdmissionId = @AdmId, @ToCareUnit = 'SICU';
    INSERT @Results SELECT 'T14', 'BR4: transfer to same unit is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T14', 'BR4: transfer to same unit is refused',
        IIF(ERROR_NUMBER() = 50031, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

/* ---------- BR5 / BR6: discharge ---------- */

-- T15: discharge before admission time
BEGIN TRY
    EXEC dbo.usp_DischargePatient @AdmissionId = @AdmId, @DischargeTime = @BeforeAdmit, @DischargeLocation = 'HOME';
    INSERT @Results SELECT 'T15', 'BR5: discharge before admission is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T15', 'BR5: discharge before admission is refused',
        IIF(ERROR_NUMBER() = 50003, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T16: discharge after admission but before the ICU stay began
BEGIN TRY
    DECLARE @BeforeIcu DATETIME2(0) = DATEADD(HOUR, 1, @T0);
    EXEC dbo.usp_DischargePatient @AdmissionId = @AdmId, @DischargeTime = @BeforeIcu, @DischargeLocation = 'HOME';
    INSERT @Results SELECT 'T16', 'BR5: discharge before ICU start is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T16', 'BR5: discharge before ICU start is refused',
        IIF(ERROR_NUMBER() = 50004, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T17: happy path, discharge closes the admission AND the open ICU stay at the same time
BEGIN TRY
    SET @DischTime = DATEADD(DAY, 2, @T0);
    EXEC dbo.usp_DischargePatient @AdmissionId = @AdmId, @DischargeTime = @DischTime, @DischargeLocation = 'HOME';
    SELECT @OutTime = out_time FROM dbo.IcuStay WHERE icu_stay_id = @IcuId;
    INSERT @Results SELECT 'T17', 'BR6: discharge also closes the open ICU stay',
        IIF(@OutTime = @DischTime
            AND EXISTS (SELECT 1 FROM dbo.Admission WHERE admission_id = @AdmId AND discharge_time = @DischTime)
            AND NOT EXISTS (SELECT 1 FROM dbo.vw_CurrentIcuOccupancy WHERE admission_id = @AdmId), 'PASS', 'FAIL'),
        CONCAT('ICU out_time = ', @OutTime);
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T17', 'BR6: discharge also closes the open ICU stay', 'FAIL',
        CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T18: cannot discharge twice
BEGIN TRY
    EXEC dbo.usp_DischargePatient @AdmissionId = @AdmId, @DischargeTime = @DischTime, @DischargeLocation = 'HOME';
    INSERT @Results SELECT 'T18', 'BR5: second discharge is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T18', 'BR5: second discharge is refused',
        IIF(ERROR_NUMBER() = 50002, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

/* ---------- BR8: diagnosis coding ---------- */

-- T19: codes get priority 1 then 2 automatically
BEGIN TRY
    EXEC dbo.usp_AddDiagnosis @AdmissionId = @AdmId, @IcdCode = '486',  @SeqNum = @Seq1 OUTPUT;
    EXEC dbo.usp_AddDiagnosis @AdmissionId = @AdmId, @IcdCode = '4019', @SeqNum = @Seq2 OUTPUT;
    INSERT @Results SELECT 'T19', 'BR8: priorities assigned 1, 2 automatically',
        IIF(@Seq1 = 1 AND @Seq2 = 2, 'PASS', 'FAIL'), CONCAT('seq = ', @Seq1, ', ', @Seq2);
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T19', 'BR8: priorities assigned 1, 2 automatically', 'FAIL',
        CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T20: same code twice on one admission
BEGIN TRY
    EXEC dbo.usp_AddDiagnosis @AdmissionId = @AdmId, @IcdCode = '486', @SeqNum = @Seq1 OUTPUT;
    INSERT @Results SELECT 'T20', 'BR8: duplicate code is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T20', 'BR8: duplicate code is refused',
        IIF(ERROR_NUMBER() = 50042, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

-- T21: code that is not in the ICD list
BEGIN TRY
    EXEC dbo.usp_AddDiagnosis @AdmissionId = @AdmId, @IcdCode = 'XXXX', @SeqNum = @Seq1 OUTPUT;
    INSERT @Results SELECT 'T21', 'BR8: unknown ICD code is refused', 'FAIL', 'No error raised';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T21', 'BR8: unknown ICD code is refused',
        IIF(ERROR_NUMBER() = 50041, 'PASS', 'FAIL'), CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

/* ---------- BR7: death in hospital ---------- */

-- T22: patient 104 is admitted and dies; the death is recorded on the patient,
-- and a later admission attempt is refused.
BEGIN TRY
    DECLARE @T104 DATETIME2(0) = DATEADD(DAY, -1, @Now);
    EXEC dbo.usp_AdmitPatient @PatientId = 104, @AdmissionType = 'EMERGENCY', @AdmitTime = @T104,
         @NewAdmissionId = @AdmId104 OUTPUT;
    EXEC dbo.usp_DischargePatient @AdmissionId = @AdmId104, @DischargeTime = @Now,
         @DischargeLocation = 'HOME', @DiedInHospital = 1;
    SELECT @Dod = date_of_death FROM dbo.Patient WHERE patient_id = 104;
    INSERT @Results SELECT 'T22', 'BR7: death recorded on admission and patient',
        IIF(@Dod = CAST(@Now AS DATE)
            AND EXISTS (SELECT 1 FROM dbo.Admission WHERE admission_id = @AdmId104
                        AND died_in_hospital = 1 AND discharge_location = 'DEAD/EXPIRED'), 'PASS', 'FAIL'),
        CONCAT('date_of_death = ', @Dod);
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Results SELECT 'T22', 'BR7: death recorded on admission and patient', 'FAIL',
        CONCAT(ERROR_NUMBER(), ': ', ERROR_MESSAGE());
END CATCH;

/* ---------- Results ---------- */
SELECT test_id, result, description, detail FROM @Results ORDER BY test_id;

SELECT
    SUM(IIF(result = 'PASS', 1, 0)) AS passed,
    SUM(IIF(result = 'FAIL', 1, 0)) AS failed
FROM @Results;
