# SQL Server Upgrade via GitHub Actions

## How It Works

Your original PowerShell used `Read-Host`/`Ask-YesNo` to pause and wait for
you to check things. GitHub Actions can't do interactive prompts, so instead:

- The workflow is split into **4 jobs** (one per upgrade stage)
- Each job is blocked by a **GitHub Environment with required reviewers**
- You see the job logs, do your manual checks, then click **Approve** in the
  GitHub UI to release the next stage
- Secrets (credentials) are stored in GitHub Secrets — never in the workflow

```
[You click Run Workflow]
        |
  Stage 1: Configure AG replicas + validate
        |
  >>> GitHub pauses — you review replica config <<<
  >>> Click Approve in GitHub UI to continue   <<<
        |
  Stage 2: Run SQL Server upgrade
        |
  >>> GitHub pauses — you review upgrade logs / version <<<
  >>> Click Approve to continue                          <<<
        |
  Stage 3: Install Cumulative Update (optional reboot first)
        |
  >>> GitHub pauses — you review CU version + replica health <<<
  >>> Click Approve to continue                               <<<
        |
  Stage 4: Final reboot + disable CredSSP
        |
  [Done]
```

---

## One-Time Setup

### 1. Repository structure

```
your-repo/
├── .github/
│   └── workflows/
│       └── sql-upgrade-node.yml        ← GitHub Actions workflow
└── scripts/
    └── SQLUpgradeModule-CI.psm1        ← Modified PS module
```

### 2. Create GitHub Environments

Go to your repo → **Settings → Environments** and create these four:

| Environment name           | Purpose / when it gates |
|----------------------------|-------------------------|
| `sql-upgrade-start`        | Confirms you intend to start |
| `sql-upgrade-pre-check`    | Before the actual upgrade runs |
| `sql-upgrade-post-upgrade` | Before CU install |
| `sql-upgrade-pre-reboot`   | Before final reboot |

For **each environment**:
- Click **Required reviewers** → add yourself and any team members who must approve
- Optionally set a **wait timer** (e.g. 10 min) so the job can't be approved
  accidentally the moment it finishes

### 3. Create GitHub Secrets

Go to **Settings → Secrets and variables → Actions → New repository secret**:

| Secret name        | Value |
|--------------------|-------|
| `SQL_SVC_USERNAME` | Domain account used for WinRM/CredSSP, e.g. `DOMAIN\svc_sqldeploy` |
| `SQL_SVC_PASSWORD` | Password for the above account |

### 4. Set up a self-hosted runner on your jump server

The workflow targets `[self-hosted, windows, sql-upgrade]` runners — a
Windows machine that has:
- WinRM connectivity to your SQL cluster nodes
- `sqlcmd` and the SqlServer PS module installed
- CredSSP configured (the script handles per-node CredSSP, but the runner
  itself needs to be a trusted WinRM host)

To register the runner:

1. Go to repo → **Settings → Actions → Runners → New self-hosted runner**
2. Follow the Windows instructions
3. When prompted for labels, add: `windows,sql-upgrade`

---

## Running the Upgrade

### Per-node order (3-node cluster example):

| Run # | `server` input      | `primary_server` input | Notes |
|-------|---------------------|------------------------|-------|
| 1     | Secondary node 1    | Primary node           | Upgrade secondary 1 |
| 2     | Secondary node 2    | Primary node           | Upgrade secondary 2 |
| —     | *(manual failover)* | —                      | Fail over AG to an upgraded secondary |
| 3     | Old primary         | New primary            | Upgrade old primary (now a secondary) |

### To start a run:

1. Go to **Actions → SQL Server Upgrade - Single Node → Run workflow**
2. Fill in the inputs:

| Input | Example |
|-------|---------|
| server | `DVEUW2GP01DBS01` |
| instance | `DVEUW2GP01DBS01\DVEUW2GP01DB` |
| primary_server | `DVEUW2GP01DBS02` |
| setup_path | `C:\Emis\SQL2022\setup.exe` |
| cu_installer | `C:\Emis\SQL2022\sqlserver2022-kb5072936-x64.exe` |
| reboot_before_cu | `true` |
| skip_final_reboot | `false` |
| debug_logging | `false` |

3. Click **Run workflow**

### Approving each stage:

When a stage finishes and the next one is waiting for approval, you will see
a yellow banner in the Actions run page:

```
This workflow is waiting for approval to deploy to sql-upgrade-pre-check
```

Click **Review deployments → check the box → Approve and deploy**.

Before approving:
- Click on the **completed stage's job** and read the log output
- Verify replica config (Stage 1), version numbers (Stages 2/3), or
  replication health (Stage 3) as you would have done interactively before

---

## Changes Made to the PowerShell Module

| Original behaviour | New behaviour |
|--------------------|---------------|
| `Ask-YesNo "Continue with upgrade?"` | Replaced by GitHub Environment approval gate |
| `Ask-YesNo "Continue with CU install?"` | Replaced by GitHub Environment approval gate |
| `Ask-YesNo "Reboot before CU?"` | Workflow `reboot_before_cu` input (set at run time) |
| `Ask-YesNo "Reboot to finalize?"` | Workflow `skip_final_reboot` input |
| `Ask-YesNo "Disable CredSSP now?"` | Stage 4 always disables CredSSP after reboot wait |
| `Get-Credential` (interactive popup) | `$SvcUsername` / `$SvcPassword` from GitHub Secrets |
| `Start-FullSQLUpgradeProcess` (monolithic) | Split into `Invoke-Stage1/2/3/4-*` functions |

All logging, AG configuration, validation, CredSSP, and upgrade/CU logic is
**unchanged** from the original module.
