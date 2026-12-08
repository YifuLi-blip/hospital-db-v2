# 2. Data Model

The schema is derived from the patient journey and business rules in
[01_business_process.md](01_business_process.md). Every design choice below traces back
to an observation (O1–O5) or a rule (BR1–BR9) from that document.

## Entity-relationship diagram

```mermaid
erDiagram
    Patient   ||--o{ Admission    : "has visits"
    Patient   ||--o{ ClinicalNote : "has notes"
    Admission ||--o{ IcuStay      : "may include"
    Admission ||--o{ Diagnosis    : "is coded with"
    Admission |o--o{ ClinicalNote : "optionally groups"
    IcdCode   ||--o{ Diagnosis    : "defines"
    CareUnit  ||--o{ IcuStay      : "first / current unit"
    Caregiver |o--o{ ClinicalNote : "writes"

    Patient {
        int patient_id PK
        date date_of_birth
        char sex
        date date_of_death "NULL = alive"
    }
    Admission {
        int admission_id PK "IDENTITY"
        int patient_id FK
        varchar admission_type
        datetime2 admit_time
        datetime2 discharge_time "NULL = still admitted"
        varchar insurance "per visit (O2)"
        varchar admitting_diagnosis "free text at front desk (O3)"
        bit died_in_hospital
    }
    IcuStay {
        int icu_stay_id PK "IDENTITY"
        int admission_id FK
        varchar first_care_unit FK
        varchar last_care_unit FK "current unit while open"
        datetime2 in_time
        datetime2 out_time "NULL = still in ICU"
    }
    Diagnosis {
        int admission_id PK,FK
        int seq_num PK "1 = primary"
        varchar icd_code FK
    }
    ClinicalNote {
        int note_id PK "IDENTITY"
        int patient_id FK "always known (BR9)"
        int admission_id FK "optional"
        int caregiver_id FK
        varchar category
        nvarchar note_text
    }
    IcdCode   { varchar icd_code PK }
    CareUnit  { varchar care_unit_code PK }
    Caregiver { int caregiver_id PK }
```

## Design decisions

| # | Decision | Reason |
|---|---|---|
| D1 | `Patient` holds only facts that never change between visits. | O1: one person, many visits. |
| D2 | `insurance` lives on `Admission`. | O2: coverage can change between visits. |
| D3 | `admitting_diagnosis` (free text) and `Diagnosis` (ICD codes) are separate. | O3: different owners, different timing, different format. |
| D4 | `IcuStay` does **not** store `patient_id`. | It is reachable through `admission_id`. Storing it twice lets the two copies disagree (an update anomaly). This is a **3NF** fix compared with the original course version. |
| D5 | `ClinicalNote` **does** store `patient_id`, and `admission_id` is nullable. | BR9: outpatient notes have no admission. Here `patient_id` is not redundant, because it cannot always be derived. |
| D6 | `Diagnosis` has a composite primary key `(admission_id, seq_num)` plus a unique `(admission_id, icd_code)`. | One code per priority slot, and no duplicate codes per admission (BR8). |
| D7 | "Is the patient alive?" is answered by `date_of_death IS NULL`, not a separate flag. | One fact stored once; a flag and a date could contradict each other. |
| D8 | `CareUnit` and `IcdCode` are lookup tables with foreign keys. | Prevents typos like `'MIUC'` and gives a single place to add new units or codes. |
| D9 | IDs for `Admission`, `IcuStay`, `ClinicalNote` use `IDENTITY`. | The database generates IDs, so two users can never choose the same one. |
| D10 | `NVARCHAR(MAX)` for note text instead of `TEXT`. | `TEXT` is deprecated, and string functions like `LEFT()` do not work on it. (In the original version I had to `CAST` it to work around this.) |
| D11 | `DATETIME2(0)` for times. | Modern type, second precision, smaller than `DATETIME`. |
| D12 | All times are Montréal local time; "now" comes from `dbo.fn_HospitalNow()`. | Azure SQL runs in UTC, so `SYSDATETIME()` would be 5 hours off (assumption A1). |

### Trade-off I chose not to take

`IcuStay` keeps only the first and current unit, not a full transfer history. This matches
the source dataset and keeps the model simple. If stakeholders need every transfer
(open question Q1), the fix is a new `IcuTransfer(icu_stay_id, from_unit, to_unit, transfer_time)` table.

## Where each business rule is enforced

Rules are enforced in **two layers**: procedures give clear error messages, and the
database itself guarantees the rule even if someone bypasses the procedures.

| Rule | Procedure check (clear message) | Database guarantee (safety net) |
|---|---|---|
| BR1 one open admission | `usp_AdmitPatient` → 50012 | Filtered unique index `UX_Admission_OneOpenPerPatient` |
| BR2 no deceased / future admission | `usp_AdmitPatient` → 50011, 50013 | — |
| BR3 ICU only during open admission, one open ICU stay | `usp_StartIcuStay` → 50020–50023 | Filtered unique index `UX_IcuStay_OneOpenPerAdmission` |
| BR4 transfer rules | `usp_TransferCareUnit` → 50030, 50031 | FK to `CareUnit` |
| BR5 discharge timing | `usp_DischargePatient` → 50001–50004 | `CK_Admission_Times`, `CK_IcuStay_Times` |
| BR6 discharge closes ICU stay | `usp_DischargePatient` (same transaction) | — |
| BR7 death recorded consistently | `usp_DischargePatient` (same transaction) | `CK_Patient_Death` |
| BR8 coding rules | `usp_AddDiagnosis` → 50040–50042 | PK `(admission_id, seq_num)`, `UQ_Diagnosis_Code`, FK to `IcdCode` |
| BR9 notes always have a patient | — | `patient_id NOT NULL` + FK |

### Filtered unique index, explained

```sql
CREATE UNIQUE INDEX UX_Admission_OneOpenPerPatient
    ON dbo.Admission(patient_id) WHERE discharge_time IS NULL;
```

A normal unique index on `patient_id` would allow only one admission per patient **ever**.
The `WHERE` clause makes uniqueness apply only to **open** admissions: a patient can have
any number of past admissions, but only one open one. Test T08 proves that even a direct
`INSERT` that skips the procedure is rejected (error 2601).

### Concurrency

Two clerks could try to admit the same patient at the same moment. Both would check
"no open admission?", both would see none, and both would insert. Two protections:

1. `WITH (UPDLOCK, HOLDLOCK)` on the check keeps it true until the transaction commits;
   the second clerk waits, then sees the first admission and gets error 50012.
2. The filtered unique index rejects the second insert even if the lock were missing.

The same pattern protects ICU stays and diagnosis numbering (`MAX(seq_num) + 1`).

## Error codes

| Number | Procedure | Meaning |
|---|---|---|
| 50001 | usp_DischargePatient | Admission not found |
| 50002 | usp_DischargePatient | Already discharged |
| 50003 | usp_DischargePatient | Discharge before admission |
| 50004 | usp_DischargePatient | Discharge before the current ICU stay began |
| 50010 | usp_AdmitPatient | Patient not found |
| 50011 | usp_AdmitPatient | Patient is deceased |
| 50012 | usp_AdmitPatient | Patient already has an open admission |
| 50013 | usp_AdmitPatient | Admission time in the future |
| 50020 | usp_StartIcuStay | Admission not found |
| 50021 | usp_StartIcuStay | Admission already discharged |
| 50022 | usp_StartIcuStay | ICU stay before admission |
| 50023 | usp_StartIcuStay | Already in an ICU unit |
| 50024 | usp_StartIcuStay, usp_TransferCareUnit | Unknown care unit |
| 50030 | usp_TransferCareUnit | Not currently in ICU |
| 50031 | usp_TransferCareUnit | Already in that unit |
| 50040 | usp_AddDiagnosis | Admission not found |
| 50041 | usp_AddDiagnosis | Unknown ICD code |
| 50042 | usp_AddDiagnosis | Code already recorded for the admission |

## Changes from the original course version (v1)

| v1 (team project, SOEN 363) | v2 (this rebuild) | Why |
|---|---|---|
| Schema designed from the dataset's columns | Schema designed from the patient journey and business rules | Start from the problem, not the data |
| `ICU.patient_id` and `Diagnoses.patient_id` duplicated | Removed; reached through `admission_id` | 3NF, no update anomalies |
| `life_status` flag + no date of death | `date_of_death` only | One fact, stored once |
| `NoteEvents.note_text TEXT` | `NVARCHAR(MAX)` | `TEXT` is deprecated |
| Free-text care units, no lookup tables | `CareUnit` lookup + FKs | Data quality |
| Foreign keys added later with `ALTER TABLE` ("ignore constraints for now") | Constraints defined with the tables | Integrity from the start |
| No stored procedures or views | 5 write procedures, 1 read procedure, 5 reporting views | Business rules enforced in one place; recurring questions answered directly |
| No automated tests | 22 tests in `sql/02_tests.sql` | Every rule is verified |
| Local SQL Server | Azure SQL Database | Managed cloud deployment |
