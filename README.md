# Hospital Database v2

An inpatient and ICU database designed from the hospital's patient journey, with business
rules enforced by constraints and stored procedures, reporting views, automated tests,
and deployment on **Azure SQL Database**.

## Background

This is a personal rebuild of a team project from my databases course (SOEN 363, Concordia,
Fall 2025). In the original, five of us built a SQL Server database on a sample of the
MIMIC-III critical care dataset; my part was writing analytical queries.

In this version I redid the whole process on my own:

1. **Business process analysis**: actors, patient journey, business rules, user stories with acceptance criteria → [docs/01_business_process.md](docs/01_business_process.md)
2. **Data model**: schema derived from those rules, with design decisions and trade-offs → [docs/02_data_model.md](docs/02_data_model.md)
3. **Implementation**: tables, constraints, filtered unique indexes, 5 reporting views, 6 stored procedures → [sql/01_create_database.sql](sql/01_create_database.sql)
4. **Testing**: 22 automated tests, one or more per business rule → [sql/02_tests.sql](sql/02_tests.sql)
5. **Deployment**: Azure SQL Database (serverless, free offer) → [docs/03_azure_deployment.md](docs/03_azure_deployment.md)

## Quick start

1. Create an Azure SQL database (or use any SQL Server 2016+).
2. Run `sql/01_create_database.sql` against it.
3. Run `sql/02_tests.sql`. Expected: **22 passed, 0 failed**.

## What the database answers

| Question | Object |
|---|---|
| Who is in the ICU right now, and for how long? | `vw_CurrentIcuOccupancy` |
| Visits, ICU stays and diagnoses per patient | `vw_PatientSummary` |
| Full history of one patient | `usp_GetPatientHistory` |
| Average length of stay by admission type | `vw_LengthOfStayByType` |
| 30-day readmissions | `vw_Readmissions30Days` |
| Most common diagnoses | `vw_DiagnosisFrequency` |

## What the procedures protect

| Operation | Procedure | Rules |
|---|---|---|
| Admit | `usp_AdmitPatient` | One open admission per patient; no deceased or future admissions |
| Send to ICU | `usp_StartIcuStay` | Only during an open admission; one open ICU stay |
| Transfer unit | `usp_TransferCareUnit` | Must be in ICU; not the same unit |
| Discharge | `usp_DischargePatient` | Valid times; closes ICU stay; records death consistently |
| Code diagnosis | `usp_AddDiagnosis` | Valid ICD code; automatic priority; no duplicates |

## Notes

- All data is small and fictional, shaped like the MIMIC-III tables. No real patient data.
- Requirements were derived from the dataset and its documentation, not from interviews
  with hospital staff; assumptions and open questions are listed in the business process doc.
- Built with AI-assisted development (December 2026). I reviewed every design decision,
  deployed it myself, and verified it with the test suite.
