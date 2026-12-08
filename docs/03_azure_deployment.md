# 3. Deploying to Azure SQL Database

Goal: run the database on **Azure SQL Database** using the free offer, then prove it works
by running the test script. Expected time: 45–90 minutes the first time.

## What you will create

```
Azure subscription
└── Resource group: rg-hospital-v2
    └── Logical SQL server: <your-name>-hospital-v2.database.windows.net
        └── Database: hospital-v2   (serverless, free offer)
```

- **Resource group**: a folder for related Azure resources. Deleting it deletes everything inside.
- **Logical SQL server**: not a machine you manage. It is the connection endpoint, admin login and firewall for your databases.
- **Database**: where the tables live. Serverless means compute scales down and auto-pauses when idle.

## Step 1. Azure account

Use one of:
- **Azure for Students** (sign up with your Concordia email; no credit card if eligible), or
- a regular **Azure free account**.

The Azure SQL Database free offer works with any subscription type. It currently includes,
per database, 100,000 vCore seconds of compute, 32 GB of data and 32 GB of backup storage
every month, with no expiry. Check the Azure portal banner for the current terms.

## Step 2. Create the database with the free offer

1. In the Azure portal, search **SQL databases** → **Create**.
2. Look for the **"Apply offer"** banner at the top and click it. You should see **"Free offer applied!"** and an estimated cost of $0/month.
3. **Basics** tab:
   - Resource group: **Create new** → `rg-hospital-v2`
   - Database name: `hospital-v2`
   - Server: **Create new**
     - Server name: something unique, for example `noahli-hospital-v2`
     - Location: **(Canada) Canada Central** or **Canada East**
     - Authentication method: **Use SQL authentication** (simplest for a first deployment)
     - Server admin login: e.g. `hospitaladmin`, plus a strong password. **Save it in a password manager; never commit it to Git.**
   - **Behavior when free limit reached**: choose **Auto-pause the database until next month**. This guarantees no charges.
4. **Networking** tab:
   - Connectivity method: **Public endpoint**
   - **Add current client IP address**: **Yes** (lets your laptop connect)
   - Allow Azure services and resources to access this server: **No** (not needed)
5. **Review + create** → **Create**. Deployment takes a few minutes.

> Why SQL authentication? It is the quickest way to connect from a laptop.
> In a real project you would prefer **Microsoft Entra ID** authentication
> (no passwords stored in apps; access managed with company accounts).

## Step 3. Connect from your laptop

Use **VS Code** with the **MSSQL** extension (Microsoft's recommended tool now that Azure
Data Studio has been retired), or **SSMS** on Windows.

In VS Code: open the SQL Server view → **Add Connection**:

| Field | Value |
|---|---|
| Server | `noahli-hospital-v2.database.windows.net` |
| Database | `hospital-v2` |
| Authentication | SQL Login |
| User / password | the admin login from step 2 |
| Encrypt | Mandatory (default) |

**If the connection fails:**
- *"Client with IP address ... is not allowed"* → in the portal, open the **SQL server** → **Networking** → add your current IP. This happens when you change Wi-Fi (home vs campus).
- *Timeout on the first try* → a serverless database that was paused takes about a minute to resume. Try again.

No laptop setup? The portal has a **Query editor** on the database page that runs SQL in the browser.

## Step 4. Create everything and run the tests

1. Open `sql/01_create_database.sql`, make sure the connection is on **hospital-v2**, and run the whole file.
   - The last two result sets show the patient summary (4 patients) and the ICU board (patient 102 in CCU).
2. Open `sql/02_tests.sql` and run the whole file.
   - The final result set should show **passed = 22, failed = 0**.
   - If a test fails, the `detail` column shows the error number and message.
3. Take a screenshot of the test results and of the database **Overview** page in the portal. That is your evidence that it runs on Azure.

To start over at any time, run `01_create_database.sql` again; it drops and recreates everything.

## Step 5. Look around (worth knowing for interviews)

On the database page in the portal:
- **Overview** → free monthly vCore seconds remaining.
- **Compute + storage** → serverless settings, auto-pause delay.
- **Backups** → point-in-time restore is automatic; you did not configure anything.
- **Microsoft Defender for SQL / Auditing** → security features you would turn on for real health data.

## Step 6. Cost and cleanup

- With the free offer and "auto-pause until next month", the database should cost $0.
- When you no longer need it: delete the resource group `rg-hospital-v2`. That removes the server and the database together.

## SQL Server vs Azure SQL Database: differences you met

| Topic | Local SQL Server | Azure SQL Database |
|---|---|---|
| Creating the database | `CREATE DATABASE` in a script | Created in the portal |
| Switching databases | `USE OtherDb` works | Not supported; connect to the database directly |
| Server time zone | Your computer's time zone | Always UTC (hence `fn_HospitalNow()`) |
| Backups, patching, high availability | Your job | Managed by Azure |
| Access | Anyone on the machine | Firewall rules + logins |
| Cost model | Buy a licence / hardware | Pay per use; serverless can pause |
