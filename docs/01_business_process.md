# 1. Business Process Analysis

This is the first step of the rebuild: understand how a hospital actually moves a patient
through an inpatient stay **before** designing any tables.

> **Scope and honesty note.** This is a learning rebuild of a university course project
> (SOEN 363, Fall 2025). No real hospital staff were interviewed. The process below is
> derived from the structure and documentation of the MIMIC-III critical care dataset,
> which reflects real hospital workflows, plus the assumptions listed in section 7.
> In a real engagement, every assumption would be validated with the people named in section 2.

---

## 2. Stakeholders and actors

| Actor | What they do in the process | What they need from the system |
|---|---|---|
| **Admitting clerk** (front desk / ER registration) | Registers the patient's arrival | Fast admission; see if the patient is already admitted |
| **Physician** | Decides on ICU transfer and discharge; writes notes | Full patient history in one place |
| **ICU nurse manager** | Manages ICU beds every shift | Who is in which ICU unit right now, and for how long |
| **Medical coder** | After discharge, assigns standard ICD diagnosis codes | Add codes in priority order without mistakes |
| **Radiologist / technicians** | Write radiology and ECG reports | Attach reports to the right patient, even outside an admission |
| **Hospital management** | Monitor quality and capacity | Length of stay, readmissions, most common diagnoses |

---

## 3. The patient journey (current process)

```
 Arrival            Admission          ICU (optional)            Discharge            Coding
 ───────            ─────────          ──────────────            ─────────            ──────
 ER / referral  →   Clerk registers →  Physician sends to   →   Physician          →  Coder assigns
 / transfer         admission:         ICU unit (MICU, SICU,    discharges:            ICD codes,
                    type, insurance,   CCU). Patient may be     time, location         priority 1..n
                    reason for visit   moved between units.     (home, rehab, ...).
                                       Leaves ICU.              Any open ICU stay
                                                                is closed.
            ── Clinical notes are written throughout (nursing, radiology, ECG, discharge summary) ──
```

Key observations that drive the design:

1. **One person, many visits.** The same patient comes back. Facts about the *person*
   (date of birth, sex) must be separate from facts about a *visit*.
2. **Insurance belongs to the visit, not the person.** A patient can be "Private" on one
   visit and "Medicare" on the next.
3. **Two kinds of "diagnosis".** At the front desk the clerk writes a free-text reason
   ("CHEST PAIN"). After discharge, coders assign standardized ICD codes. These are
   different data with different owners and timing, so they are stored separately.
4. **ICU is a sub-stay inside an admission.** A patient can be admitted without ever
   going to the ICU, and an ICU stay can involve moving between units.
5. **Some notes have no admission.** An outpatient chest X-ray belongs to a patient but
   not to any hospital stay.

---

## 4. Business rules

These are the rules the database must protect. Each one is enforced in a specific place
(see the data model doc), and each one has a test in `sql/02_tests.sql`.

| ID | Rule | Why it matters |
|---|---|---|
| **BR1** | A patient can have **at most one open admission** at a time. | Two open admissions means two beds and two charts for one person. |
| **BR2** | A deceased patient cannot be admitted. Admission time cannot be in the future. | Data quality; prevents registration errors. |
| **BR3** | An ICU stay can only start during an **open** admission, not before the admission began, and an admission can have **at most one open ICU stay**. | A patient cannot physically be in two ICU beds. |
| **BR4** | Moving between ICU units updates the patient's current unit; moving to the same unit is an error. | Bed management depends on the current unit being correct. |
| **BR5** | Discharge must happen after admission and after the ICU stay began; an admission cannot be discharged twice. | Length-of-stay reports would be wrong otherwise. |
| **BR6** | Discharging a patient **automatically closes** any open ICU stay at the same time. | Otherwise the ICU board shows a patient who has gone home. |
| **BR7** | If the patient died in hospital, the admission is flagged and the patient's date of death is recorded. | One fact, recorded consistently in both places. |
| **BR8** | Diagnosis codes must exist in the ICD list, get the **next priority number** automatically (1 = primary), and the same code cannot be added twice to one admission. | Coders work fast; the system should prevent gaps and duplicates. |
| **BR9** | Every clinical note belongs to a patient; linking it to an admission is optional. | Supports outpatient reports (observation 5). |

---

## 5. User stories and acceptance criteria

**US-1 Admit a patient** (BR1, BR2)
*As an admitting clerk, I want to register a patient's arrival so that the hospital knows
they are in the building and why.*
- Given a living patient with no open admission, when I admit them, then a new open admission is created and its ID is returned.
- Given a patient who is already admitted, when I try to admit them again, then the system refuses with a clear message.
- Given a patient recorded as deceased, when I try to admit them, then the system refuses.

**US-2 Send a patient to the ICU** (BR3)
*As a physician, I want to record that my patient was moved to an ICU unit so that the ICU team can see them.*
- Given an open admission with no open ICU stay, when I start an ICU stay in MICU, then the patient appears on the ICU occupancy view in MICU.
- Given a patient already in an ICU unit, when I try to start a second ICU stay, then the system refuses.

**US-3 Move between ICU units** (BR4)
*As an ICU nurse manager, I want to record transfers between units so that the bed board is accurate.*
- Given a patient in MICU, when I transfer them to SICU, then the occupancy view shows SICU.

**US-4 Discharge a patient** (BR5, BR6, BR7)
*As a physician, I want to discharge a patient so that the stay is closed and the bed is freed.*
- Given an open admission with an open ICU stay, when I discharge, then both the admission and the ICU stay are closed with the same time.
- Given a discharge time earlier than the admission time, when I discharge, then the system refuses.
- Given an admission already discharged, when I discharge again, then the system refuses.

**US-5 Code diagnoses** (BR8)
*As a medical coder, I want to add ICD codes in priority order so that billing and statistics are correct.*
- Given an admission with no codes, when I add two codes, then they get priority 1 and 2.
- Given a code already on the admission, when I add it again, then the system refuses.
- Given a code that is not in the ICD list, when I add it, then the system refuses.

**US-6 See who is in the ICU** (reporting)
*As an ICU nurse manager, I want a live list of ICU patients by unit and hours in ICU so that I can plan each shift.*

**US-7 Monitor quality** (reporting)
*As hospital management, I want to see average length of stay by admission type, 30-day
readmissions, and the most common diagnoses so that I can spot problems early.*

---

## 6. Questions the system must answer (reporting requirements)

| Question | Asked by | Answered by |
|---|---|---|
| Who is in the ICU right now, in which unit, for how long? | ICU nurse manager, every shift | `vw_CurrentIcuOccupancy` |
| How many visits, ICU stays and diagnoses does each patient have? | Physicians | `vw_PatientSummary` |
| What is the full history of this patient? | Physicians | `usp_GetPatientHistory` |
| How long do patients stay, by admission type? | Management | `vw_LengthOfStayByType` |
| Which patients came back within 30 days of discharge? | Management (quality indicator) | `vw_Readmissions30Days` |
| What are the most common diagnoses, and how often are they primary? | Management, coders | `vw_DiagnosisFrequency` |

---

## 7. Assumptions and open questions

Assumptions made in this design (to validate with stakeholders):

- **A1.** All times are recorded in the hospital's local time (Montréal). The database server may run in UTC (Azure SQL does), so "now" is converted explicitly.
- **A2.** ICU transfers only need the *first* and *current* unit, matching how the source dataset records ICU stays. A full transfer history is out of scope (see Q1).
- **A3.** Coding can happen during or after the stay; the system does not force coders to wait for discharge (see Q2).
- **A4.** Patient identifiers are internal numbers. Real identifiers such as the RAMQ health card number are deliberately not stored in this learning version.

Open questions for stakeholders:

- **Q1.** Does the ICU team need the full sequence of transfers (MICU → SICU → MICU), with times? If yes, add an `IcuTransfer` table.
- **Q2.** Should diagnosis coding be blocked until discharge?
- **Q3.** Who is allowed to see clinical notes? Under Québec's Law 25, access to health information should be limited to people who need it; this would be implemented with database roles or row-level security.
- **Q4.** Should a readmission count if the second visit was planned (ELECTIVE)? Many quality programs exclude planned readmissions.
