# CMS-1500 Review Portal — installation and operations

## What you receive

- A container image, `ghcr.io/sofortune81/cms1500-portal:<version>` (or a `.tar` file for hosts without registry access).
- A licence issued to your organisation, sent as text in your onboarding email. It carries an expiry date, a maintenance date, and a seat count.
- Registry credentials (a username and a token) in a separate email, unless you were sent a `.tar` file.
- This folder: `README.md`, `LICENSE.md`, `docker-compose.yml`, `portal.env.template`, `install.sh`, `install.ps1`, `update.sh`, `update.ps1`, `update_watcher.sh`, `update_watcher.ps1`, `install_watcher.sh`, `install_watcher.ps1`.

## Requirements

- **Linux:** Docker Engine 24+, and an account that may talk to the Docker daemon
  (`docker info` works). That is all — if the host has no Docker Compose plugin (the
  `docker.io` package on Debian and Ubuntu leaves it out), `install.sh` adds it for you, taking
  it out of the portal image rather than downloading anything. It goes in your own
  `~/.docker/cli-plugins/`, so it affects nothing else on the host, and an air-gapped `.tar`
  install works the same way.
- **Linux host** (Docker Engine 24+) **or native Windows service** (Windows Server 2022 or
  Windows 11, physical or virtual, Windows PowerShell 5.1 — no Docker, WSL or Hyper-V needed).
  See **Windows native install** below for the native path.
- **Docker Desktop on Windows Server is unsupported.** Docker Desktop on Windows 11 remains
  supported through `install.ps1` in this bundle: set it to Linux containers. Our scripts are
  not code-signed, so if PowerShell refuses to run one, start it like this instead — this
  allows the one script, and changes nothing on the machine:

      powershell -ExecutionPolicy Bypass -File .\install.ps1 -Version <version>

- **A Windows VM running Docker needs nested virtualization** on its hypervisor; without it
  Docker's Linux engine never starts (`docker login` answers `500 Internal Server Error` on
  `dockerDesktopLinuxEngine`). Use the native Windows service instead.
- **Native Windows:** the `data` folder on a BitLocker volume; endpoint-protection exclusions
  as printed by the preflight.
- The `data/` folder on an encrypted volume. It will hold patient data.
- Outbound HTTPS to AWS (Textract, Bedrock) and, unless your policy forbids it, to the licence server.
  A native Windows install that applies updates from the portal also downloads the release zip
  from Amazon S3 over HTTPS (`*.s3.amazonaws.com`), through a link the licence server
  issues.
- Ports 80 and 443 free on the host — the installer-managed HTTPS proxy publishes them, so
  nothing else on the host may hold them. Port 8000 is never exposed. For a `public`
  certificate you also need a public DNS name pointing at the host.
- Your reviewers reach the portal over the LAN or VPN at `https://<hostname>`.

## Before you install: AWS and Microsoft sign-in

The installer asks for AWS keys and, if you choose Microsoft sign-in, for values from an Azure
app registration. Both live in **your** accounts, not ours. Set them up first using the steps
below. If you would rather start without them, press Enter at the AWS prompts, choose `local`
sign-in, and come back to this section later.

### AWS

The portal reads each claim with Amazon Textract. The optional vision second pass uses Amazon
Bedrock. Both run in your AWS account and bill to it. You need an AWS account and someone who
can create IAM users in it.

1. **Accept the AWS Business Associate Addendum.** Claim images are patient data. Sign in to
   the AWS console as the account's root user or an administrator, open **AWS Artifact** →
   **Agreements**, and accept the **AWS Business Associate Addendum** for this account (or for
   your organisation, if you use AWS Organizations). Do this before any real claim is processed.
2. **Choose a region.** Pick one region and use it everywhere below. It must:
   - be on AWS's list of HIPAA-eligible services for Textract, and for Bedrock if you will use
     the vision pass;
   - offer the vision model `qwen.qwen3-vl-235b-a22b`, if you will use the vision pass. To
     check, open the Bedrock console in that region → **Model catalog** and search for "Qwen3
     VL".

   Write the region code down in lower case, for example `us-east-1`. The installer asks for
   it.
3. **Create the permissions policy.** Open **IAM** → **Policies** → **Create policy** →
   **JSON**. Paste the policy below. Replace `us-east-1` in the Bedrock ARN with your region.
   Choose **Next**, name the policy `cms1500-portal`, and choose **Create policy**.

       {
         "Version": "2012-10-17",
         "Statement": [
           {
             "Sid": "ClaimTextExtraction",
             "Effect": "Allow",
             "Action": [
               "textract:DetectDocumentText",
               "textract:AnalyzeDocument"
             ],
             "Resource": "*"
           },
           {
             "Sid": "ClaimVisionSecondPass",
             "Effect": "Allow",
             "Action": [
               "bedrock:InvokeModel"
             ],
             "Resource": [
               "arn:aws:bedrock:us-east-1::foundation-model/qwen.qwen3-vl-235b-a22b"
             ]
           },
           {
             "Sid": "AdministrationCostPanelOptional",
             "Effect": "Allow",
             "Action": [
               "ce:GetCostAndUsage"
             ],
             "Resource": "*"
           }
         ]
       }

   What each part does:
   - `ClaimTextExtraction` is required, because Textract reads every claim.
   - `ClaimVisionSecondPass` is needed only if you turn on the vision pass.
   - `AdministrationCostPanelOptional` lets the Administration screen show your AWS spend. You
     can delete this block.

   After install, Administration → AWS connection → **Setup instructions** shows the exact
   policy for your saved region and model. If it ever differs from the one above, use the one
   on that screen.
4. **Create the IAM user.** Open **IAM** → **Users** → **Create user**. Name it
   `cms1500-portal` and leave **Provide user access to the AWS Management Console** unticked.
   On the permissions step choose **Attach policies directly**, tick `cms1500-portal`, then
   choose **Next** → **Create user**.
5. **Create its access key.** Open the new user → **Security credentials** → **Create access
   key**. For the use case choose **Application running outside AWS**, then **Next** →
   **Create access key**. Copy the **Access key ID** and the **Secret access key** now. AWS
   shows the secret only once. Keep the key only in a password manager until you paste it into
   the installer.
6. **Vision model access (only if you will use the vision pass).** Open the Bedrock console
   in your region. If it has a **Model access** page, make sure `Qwen3 VL 235B A22B` shows
   **Access granted**, and request it if not. Newer accounts have serverless models switched on
   already. **Test connection** (step 9) confirms access either way.
7. **Cost Explorer (optional).** The Administration cost panel needs Cost Explorer. It is off
   in a new account: open **Billing and Cost Management** → **Cost Explorer** once to enable
   it. The first data appears about a day later.
8. **Set a budget alarm (recommended).** The portal bills AWS without a human click in two
   cases: the watched-folder scan, and the vision pass once it is on. Open **Billing and Cost
   Management** → **Budgets** → **Create budget** and create a monthly cost budget with an
   email alert, so an unexpected run is noticed within a day.
9. **Give the key to the portal.** Paste the key ID, secret and region at the installer's AWS
   prompts. Alternatively, press Enter there and enter them after install under
   **Administration → AWS connection → Access key**. Either way, choose **Test connection**
   on that screen after the first sign-in. It makes one real Textract call and one Bedrock
   call, costing about $0.01, and names any permission that is missing.

**Rotating the key:** create a second access key on the same IAM user and paste it under
Administration → AWS connection. Run **Test connection**, then deactivate and delete the old
key in IAM. A user can hold two keys at once, so there is no downtime.

**Running on AWS already?** If the host is an EC2 instance, you can attach the policy to the
instance's IAM role instead of creating a user and key. Leave the installer's key prompt blank,
then choose **Host credentials** under Administration → AWS connection.

### Microsoft sign-in (Entra ID)

Skip this part if you will use `local` sign-in, where accounts and passwords are managed in the
portal. For Microsoft sign-in, someone who can create app registrations in your Microsoft 365
tenant registers the portal once:

1. **Know the portal's address.** The redirect URI is `https://<hostname>/auth/callback`,
   where `<hostname>` is the name users will type (the installer asks for it). The path
   `/auth/callback` is fixed.
2. **Register the app.** Sign in to the **Microsoft Entra admin center**
   (`entra.microsoft.com`) → **Identity** → **Applications** → **App registrations** → **New
   registration**.
   - **Name:** anything your users will recognise on Microsoft's consent screen, for example
     `Claims Review Portal`.
   - **Supported account types:**
     - **Accounts in this organizational directory only (Single tenant)** is the right choice
       for almost every clinic: only your own staff can sign in.
     - **Accounts in any organizational directory (Multitenant)** is only for staff spread
       across several Microsoft 365 organisations.
   - **Redirect URI:** set the platform to **Public client/native (mobile & desktop)** — **not
     Web and not Single-page application**. Then enter `https://<hostname>/auth/callback`.
     The portal signs in without a client secret, using PKCE. With a **Web** redirect, Microsoft
     rejects the sign-in with error `AADSTS7000218`.
   - Choose **Register**.
3. **Allow public client flows.** In the new registration open **Authentication**, set **Allow
   public client flows** to **Yes**, and choose **Save**.
4. **Leave everything else alone.** Do not create a client secret or certificate: the portal
   never uses one. The default **Microsoft Graph → User.Read** permission is enough. The portal
   asks only for `openid profile email`. Also skip app roles unless you want them (see
   *Roles from Entra* below).
5. **Copy two values** from the registration's **Overview** page:
   - **Application (client) ID**, a GUID. The installer asks for it.
   - **Directory (tenant) ID**, a GUID. For a single-tenant registration, this is what you
     type at the installer's `Directory (tenant) ID` prompt. For a multitenant one, type
     `organizations` there instead, and list the tenant GUIDs you expect at the next prompt.
     Another organisation's tenant GUID is public. It is the GUID in the `issuer` value at
     `https://login.microsoftonline.com/<their-email-domain>/.well-known/openid-configuration`.
6. **Consent.** The first person from each organisation to sign in sees Microsoft's
   permission prompt for the app (sign-in and basic profile). If your tenant blocks user
   consent, an administrator opens the registration → **API permissions** → **Grant admin
   consent for <your organisation>** once.
7. **Who gets in.** Signing in with Microsoft does not by itself give access. The installer
   binds the first administrator to their Microsoft address. Anyone else's first Microsoft
   sign-in creates an **inactive** account, and an administrator activates it and sets its
   role under Administration → Users. To restrict sign-in further at Microsoft's end, open
   **Enterprise applications** → your app → **Properties** and set **Assignment required** to
   **Yes**. Then assign users or groups under **Users and groups**.

**Adding another address later** (for example moving from `http://localhost:8000` testing to
`https://<hostname>`): open the registration → **Authentication** and add the new URI under the
same **Mobile and desktop applications** platform. Old and new URIs both keep working.

**Roles from Entra (optional, single-tenant only).** To manage portal roles in Entra instead of
on the Administration screen:
1. In the registration → **App roles**, create roles with the values `Admin`, `Reviewer` and
   `Billing`.
2. Assign them to users under **Enterprise applications** → your app → **Users and groups**.
3. Add `ENTRA_ROLE_SOURCE=claims` to `portal.env` and restart the portal.

Each sign-in then takes its role from Entra, and someone with no role is refused. The portal
refuses to start in this mode with a multitenant `ENTRA_TENANT_ID`.

## First install

1. Unpack the archive from your onboarding email on the host and put the folder where you want
   it to live, for example `/opt/cms1500` on Linux or `C:\cms1500` on Windows. Everything below
   runs in that folder. On Windows, unpack it signed in as the user who runs Docker Desktop:
   `install.ps1` makes the folder private to that user, SYSTEM and Administrators, because it
   will hold patient data and the portal's secrets. If another account owns the folder, that
   account keeps access too, and the script says so. If anything in the
   folder is still open to every user, it stops before installing anything and prints the
   commands that fix it.
2. Run the installer for your host OS:

       sh install.sh                                 # Linux
       .\install.ps1                                 # Windows

   **If we sent you a `portal-<version>.tar` file**, leave it in this folder: the installer
   finds it, takes the version from its name, and never asks for registry credentials.

   **Otherwise** it asks for the version from your onboarding email. You can pass it instead,
   which is what a scripted install does:

       sh install.sh <version>                       # Linux
       .\install.ps1 -Version <version>              # Windows

   Naming the file explicitly still works, and must come straight after the version on Linux:

       sh install.sh <version> --tarball portal-<version>.tar
       .\install.ps1 -Version <version> -Tarball portal-<version>.tar

3. **Registry sign-in.** With no tarball to load, the installer runs `docker login ghcr.io` and asks
   for the username and token from your registry-credentials email. Paste the token at the
   password prompt; nothing is echoed as you type.

4. **The licence terms** print in full, then:

       Type ACCEPT to accept these terms on behalf of your organisation:

   Type `ACCEPT` in capitals. Anything else stops the install and writes nothing.

5. **The settings**, in this order. Press Enter to take the value in brackets.

   - `AWS access key id — paste it now, or press Enter to set it up later on the Administration
     screen` — both are fully supported. Pressing Enter leaves the keys blank and you enter
     them later, signed in, under Administration → AWS connection. How to create the key:
     **Before you install → AWS**.
   - `AWS_SECRET_ACCESS_KEY` — asked only when you pasted a key id. The secret is not echoed.
   - `AWS_REGION [us-east-1]` — the region of the AWS account covered by your BAA, lower case.
   - `HTTPS — internal = certificate from the portal's own CA (any LAN name; browsers warn until
     you trust it), public = Let's Encrypt (needs public DNS and inbound ports 80 and 443),
     files = your own certificate in certs/, none = no HTTPS proxy (you provide TLS yourself)
     (internal/public/files/none) [internal]` — asked before the sign-in questions, because the
     Microsoft redirect URI default is built from the hostname. The installer starts a second
     container, the HTTPS proxy, that terminates TLS and is the only part of the portal the
     network can reach; the portal itself stays on `127.0.0.1:8000`.
     - `internal` (the default) works with any name, including `.lan` names no public
       certificate authority will issue for. Browsers warn until the portal's own root
       certificate is trusted — see **TLS** below. This is the right choice for almost every
       install on a private network.
     - `public` gets a real certificate from Let's Encrypt. Choose it only when a public DNS
       name points at this host and inbound ports 80 and 443 reach it from the internet. There
       is no client-side trust step.
     - `files` is for a certificate you already have (for example from your organisation's CA).
       Put `certs/fullchain.pem` and `certs/privkey.pem` in the `certs/` folder before the
       install finishes starting the proxy.
     - `none` leaves the portal on `127.0.0.1:8000` and puts no proxy in front of it — choose
       this only when you will terminate TLS yourself.
   - `Hostname users will type, e.g. portal.yourclinic.lan` — asked whenever the mode is not
     `none`; no answer, no install. It sets `PORTAL_HOSTNAME` in `portal.env` and is the
     hostname in the default Microsoft redirect URI.
   - `Networks allowed to reach the portal, space-separated
     [10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10]` — the proxy answers every other
     address with 403. Press Enter to allow the usual private ranges and the CGNAT range VPN
     overlays use; list your own CIDRs to narrow it. **On Windows this question is not asked:**
     Docker Desktop NATs every inbound connection, so all clients reach the proxy from one
     address and a network list can only block everyone or no one. The installer writes
     `0.0.0.0/0 ::/0` instead, says so, and tells you to use the Windows firewall.
   - `Sign-in — local = accounts and passwords managed in the portal, entra = sign in with
     Microsoft (needs an Azure app registration) (local/entra) [local]` — `local` gives password
     accounts that you manage on the Administration screen. `entra` is Microsoft sign-in, and
     then asks for three more values, all from one Azure app registration. Type `back` at any of
     the three to return to this question and choose `local` instead; Ctrl-C cancels the whole
     installer and writes nothing.
     The app registration is **yours, not ours** — the redirect URI is your host, so you create
     it in your own Azure tenant. Step by step: **Before you install → Microsoft sign-in**.
     - `Application (client) ID from the Azure app registration (a GUID)`
     - `Directory (tenant) ID` — one of three:
       - a **tenant GUID**: only that one organisation can sign in. Register the app for
         "Accounts in this organizational directory only".
       - `'organizations'`: any work or school account, from any organisation.
       - `'common'`: the same, plus personal Microsoft accounts.
       The last two are multi-tenant, are typed exactly as quoted, and need the app registered
       for "Accounts in any organizational directory".
     - `Allowed tenant GUIDs, comma-separated` — asked only after `organizations` or `common`.
       **Leaving it blank lets any organisation's accounts reach the sign-in screen**, and the
       admin-activation step is then the only thing keeping them out: a first Microsoft sign-in
       creates an *inactive* account that an administrator must activate. List the tenant GUIDs
       you expect unless you mean to allow all of them.
     - `Redirect URI — https://<your portal host>/auth/callback, registered on that app
       registration` — the `/auth/callback` path is fixed; register that exact URL in Azure or
       Microsoft refuses the sign-in before the portal ever sees it. For a local http test
       before you have a hostname, the portal's own default is
       `http://localhost:8000/auth/callback`.
       With the Azure CLI (`az login` first), look at both platforms — the existing URIs may be
       under `web` or under `publicClient`, and the new one goes on the same list as theirs.
       Each `update` replaces that platform's whole list, so repeat every URI the `show` prints:

           az ad app show --id <application-client-id> \
             --query "{web:web.redirectUris, publicClient:publicClient.redirectUris}"
           az ad app update --id <application-client-id> --public-client-redirect-uris \
             "http://localhost:8000/auth/callback" "https://<your portal host>/auth/callback" \
             <every other URI from the show>

       Moving an existing install between http and https (either direction) means adding the
       new URI here as well — the old one may stay; both keep working.
   - `Allow the daily licence check-in? The portal works either way [Y/n]` — `y` unless your
     network policy forbids it; see **Licence** below for what is sent.

6. **Your licence.** Easiest: **before you run the installer, save the licence from your
   onboarding email as a file ending `.lic` in this folder** — the block between the marker
   lines, starting with a `{`. Marker lines may be left in; the installer strips them. It then
   finds the file on its own and says so:

       Using licence file acme.lic found in this folder.

   If the folder holds more than one `.lic` file it asks which; `--licence-file <name>` names one
   outright (a relative name is looked for in this folder).

   With no `.lic` file it falls back to asking you to paste the block. Note that the `LIC-…`
   **licence ID is not the licence** — the licence is the JSON block, and pasting the ID alone is
   refused with that explanation.

   Either way your own file stays where you put it; the installer writes its own copy to
   `data/portal.lic`, which is the one the portal reads.

7. The installer writes `portal.env` (your settings, readable only by you) and `data/portal.lic`
   (your licence), starts the portal, and waits for it to answer. **`portal.env` is also how the
   host remembers it is installed: running the installer again refuses with "portal.env exists"
   rather than overwriting your settings.** Use `update.sh` / `update.ps1` after this.

8. **The first administrator.** The installer asks for a sign-in id and a display name — and, if
   you chose `entra`, that person's **Microsoft sign-in address** as well. It creates the account,
   and with `entra` also binds it to that address, so their Microsoft sign-in lands on it.

   - **`local` sign-in:** it prints a one-time **activation token** and then says the token is
     single-use and expires in 48 hours. Copy it now; it is never shown again.
   - **`entra` sign-in:** no activation token is shown — the portal refuses passwords in that
     mode, so it would be a credential nobody can use. It names the address the account is
     bound to instead.

   If the install stopped before this point, or a step failed, the installer prints the exact
   command or commands that finish the job. Run those rather than re-running the installer.

9. **HTTPS.** The installer has already started it — the last thing it prints is
   `The portal is served at https://<hostname>`. In `internal` mode it also prints where the
   root certificate is: `caddy-data/caddy/pki/authorities/local/root.crt`. Import that on each
   client before anyone signs in (see **TLS** below); until it is trusted, browsers warn.

10. **First sign-in.** Open `https://<hostname>/app`.

    - **`local`:** enter the administrator's sign-in id, choose a password, then open
      **First sign-in? Enter your activation token** and paste the token from step 8.
    - **`entra`:** choose **Sign in with Microsoft** as the bound person. There is no password
      and no token.

    The first administrator to sign in is then shown the **licence terms** and must tick
    "I accept these terms on behalf of my organisation" and choose **Accept and continue** before
    the portal can be used. Anyone else who signs in first sees "An administrator must accept the
    licence terms" and cannot go further.

**If the Microsoft binding was skipped** — you ran the installer non-interactively, or the
binding step failed — do it before that person signs in. An unbound Microsoft sign-in creates a
second, inactive account, and no active administrator is left to activate it:

    docker compose --env-file portal.env exec -T portal python -P -m dev_tools.portal_user_admin \
      --db /data/runtime/review_portal/review_portal.db set-upn <sign-in-id> <name@your-domain>

## Windows native install

Skip this section for Docker Desktop hosts — use **First install** above. This path installs
the portal and its HTTPS proxy as two Windows services, natively: no Docker, WSL, Hyper-V, or
typed command. Check the hash, double-click, follow the wizard, finish on the portal's address.

1. **Check the download.** Beside `CMS1500-Setup-<version>.exe` is a `.sha256` file (we also
   send `portal-<version>-windows.zip` and its own `.sha256` — see the fallback at the end of
   this section). In PowerShell, from the folder holding the exe and its `.sha256`:

       Get-FileHash CMS1500-Setup-<version>.exe -Algorithm SHA256

   The hash it prints must match the one in the `.sha256` file. If it does not, download again
   and do not run it.

2. **Double-click `CMS1500-Setup-<version>.exe`.** It is not code-signed for this pilot, so
   Windows shows a SmartScreen warning that it is from an unrecognized publisher. Click
   **More info**, then **Run anyway**. Setup asks Windows for administrator rights next.

3. **Follow the wizard.** It asks the same questions the installer always asked, one page at a
   time — Welcome, Licence terms, Licence file (browse to the `.lic` file saved from your
   onboarding email), Folders (install and patient-data folders; both must be new or empty),
   Sign-in (local accounts or Microsoft/Entra ID; also collects the first administrator), AWS
   (paste the access key and secret, or tick **Enter the keys later in the portal (Administration
   → AWS connection)** — a rejected key never blocks the install; Setup says so and leaves the
   fields blank instead), Network (the hostname other PCs will use, defaulting to this PC's own
   name, and the allowed CIDRs), Ready (a summary — nothing is written before this page),
   Install, Finish. If the patient-data drive is not BitLocker-protected, Setup stops here and
   asks you to confirm it is encrypted some other way before continuing.

4. **Finish page.** Shows the portal's address, then any preflight warnings underneath. With
   local sign-in it also shows the first administrator's one-time **activation token** — copy it
   now, it is never shown again. On a fresh install only, an unticked **Trust the portal
   certificate on this PC** option adds the certificate to the signed-in Windows account's own
   store (not the machine's) so that account's browser stops warning; tick it if you plan to
   sign in from this PC.

5. **Existing install.** Point Setup at a PC that already has the portal and it skips straight to
   an update — no licence, sign-in, AWS or network pages, since it already has that information.
   An older Setup than the version already installed is refused; use **Roll back to previous
   version** in the Start menu instead of an older installer.

6. **Uninstall.** Apps & features → CMS-1500 Review Portal → Uninstall removes the update
   watcher and nightly backup scheduled tasks, both Windows services and the firewall rules. **It never removes the patient-data folder** and
   tells you where it is — back it up first if you mean to keep it. Reinstalling into the same
   install folder is refused until that folder is deleted.

7. **Start menu.** Open portal, Restart portal, Portal status (prints the logs path — there is no
   separate Logs folder shortcut, since the logs are readable only by Administrators and
   SYSTEM), Back up now, Roll back to previous version.

8. **If your site's policy blocks unsigned executables.** We also send
   `portal-<version>-windows.zip` and its own `.sha256`. Unpack it somewhere only administrators
   can write, then double-click `Install.cmd` (or `Update.cmd` on a PC that already has the
   portal) at its root instead of the exe — each asks Windows for administrator rights, then runs
   the same install through console prompts. Ctrl+V does not paste into those prompts; right-click
   to paste instead.
   A zip install uninstalls with `Uninstall.cmd` from the same folder, not from Apps & features;
   `README.md` in the zip lists what it removes and keeps.

`LICENSE.md` (inside the zip, or shown by the wizard) is the licence terms; installing accepts
them either way. Configuration and operation below — TLS, licensing, troubleshooting — apply to
both install paths; only the service registration and file layout differ.

**Scripted or repeat installs.** `install.ps1`, `update.ps1`, `rollback.ps1` and `backup.ps1`
inside the zip are the engine the wizard and the `.cmd` launchers both drive unattended; an
elevated PowerShell prompt can still call them directly with flags (`-InstallRoot`, `-DataRoot`,
`-AllowedRanges`, `-ServiceAccount`, `-AnswersFile`, `-CheckOnly`) to provision several hosts
without answering the wizard's pages each time. Logs land in
`<InstallRoot>\logs\portal\` and `<InstallRoot>\logs\proxy\`. Schedule `backup.ps1` nightly,
elevated, with `<InstallRoot>` filled in:

    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
                 -Argument '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "<InstallRoot>\scripts\backup.ps1"'
    $trigger = New-ScheduledTaskTrigger -Daily -At 1:30am
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName 'CMS-1500 portal backup' -Action $action -Trigger $trigger -Principal $principal

Keep that task name: uninstalling the portal removes the task by it.

Run the task as `SYSTEM`, as above, only if the install used `-GrantSystem`; otherwise SYSTEM
cannot read `<DataRoot>` and the task must run as a member of the local Administrators group
instead (`-UserId '<domain>\<account>' -LogonType Password`). This backup is local only — copy
`<DataRoot>\backups\` to your own off-host encrypted storage; nothing here ships a copy off-host.

That task covers the database only. **Backups** below says what else to copy off the host and why
the audit and retention jobs matter; on a native install, register them like this, with the same
`$principal`:

    $python = '<InstallRoot>\current\python\python.exe'
    $db     = '"<DataRoot>\runtime\review_portal\review_portal.db"'
    $jobs = @(
      @('CMS-1500 portal audit check', "-m dev_tools.audit_pack --db $db --verify-only", (New-ScheduledTaskTrigger -Daily -At 2:00am)),
      @('CMS-1500 portal audit pack', "-m dev_tools.audit_pack --db $db --out `"<DataRoot>\backups`"", (New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 2:30am)),
      @('CMS-1500 portal retention', "-m dev_tools.retention_job --db $db --execute --processed-dir `"<DataRoot>\processed_claims`" --pending-dir `"<DataRoot>\pending_claims`"", (New-ScheduledTaskTrigger -Weekly -WeeksInterval 4 -DaysOfWeek Sunday -At 3:00am))
    )
    foreach ($job in $jobs) {
      $action = New-ScheduledTaskAction -Execute $python -Argument $job[1] -WorkingDirectory '<DataRoot>'
      Register-ScheduledTask -TaskName $job[0] -Action $action -Trigger $job[2] -Principal $principal
    }

Uninstalling the portal lists these three tasks but does not remove them; delete them in Task
Scheduler. What to copy off the host is `<DataRoot>` and `<InstallRoot>\portal.env`.

**Never delete `<DataRoot>` without a backup** — it holds the licence and the patient database.

## TLS

Do not try the portal over plain `http://` first. `SESSION_COOKIE_SECURE=1` in `portal.env` means
the browser drops the session cookie over http, so a sign-in appears to succeed and the very next
click is signed out again. Set up TLS first — the installer already did.

**What the installer set up.** A second container, `cms1500-proxy`, runs beside the portal as a
compose service named `proxy` (compose profile `tls`, switched on by `COMPOSE_PROFILES=tls` in
`portal.env`). It is a copy of Caddy pinned by us, it publishes ports 80 and 443 on the host, and
it is the only part of the portal the network can reach: it terminates TLS for
`PORTAL_HOSTNAME`, refuses every address outside `PORTAL_ALLOWED_RANGES` with 403, and forwards
to the portal, which still listens on `127.0.0.1:8000` only. The two talk over a private compose
network with a fixed address for the proxy (`PROXY_SUBNET`, `PROXY_IP` in `portal.env`); the
portal believes forwarded client addresses only from that one address (`FORWARDED_ALLOW_IPS`).
The proxy writes its access log to stdout — `docker compose --env-file portal.env logs proxy`.

**Trusting the internal root certificate** (`internal` mode). Until each client trusts the
portal's own certificate authority, browsers warn. The root certificate is
`caddy-data/caddy/pki/authorities/local/root.crt` in this folder (created on first start). To
import it:

- **Windows:** copy the file to the PC, double-click it, choose **Install Certificate** →
  **Local Machine** → **Place all certificates in the following store** → **Trusted Root
  Certification Authorities** → **Finish**. Or, from an elevated prompt in the folder holding
  the file: `certutil -addstore -f ROOT root.crt`. Restart the browser.
- **macOS:** copy the file to the Mac and run
  `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain root.crt`,
  or open **Keychain Access**, drag the file into the **System** keychain, double-click the
  imported certificate, and set **Trust** to **Always Trust**. Restart the browser.

**Switching TLS mode or hostname later.** Edit `PORTAL_TLS_MODE` and/or `PORTAL_HOSTNAME` in
`portal.env`, then run `docker compose --env-file portal.env up -d` — compose recreates the
proxy with the new values. Switching to or from `none` also means setting `COMPOSE_PROFILES` to
`tls` or empty in the same file. There is no other proxy setting to
edit: the rest is inside the proxy image, and a `Caddyfile` left in this folder by an older version
is not read.

**Renewing a `files`-mode certificate.** Replace `certs/fullchain.pem` and
`certs/privkey.pem` with the renewed files, then run
`docker compose --env-file portal.env restart proxy`. There is nothing else to renew — the
portal never holds the certificate. Replacement private key files should be readable only by
you: `chmod 600 certs/privkey.pem`.

**Allowed networks.** `PORTAL_ALLOWED_RANGES` in `portal.env` is the space-separated list of
CIDRs the proxy answers; every other address gets 403. The installer set it to your answer —
`10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10` when you pressed Enter, which covers the
usual private ranges and VPN overlays. Narrow it to your LAN or VPN, or widen it, by editing the
line and running `docker compose --env-file portal.env up -d`. **On Windows the installer wrote
`0.0.0.0/0 ::/0` instead** — Docker Desktop NATs every inbound connection, so all clients reach
the proxy from one address and a network list can only block everyone or no one. Restrict who can
reach the portal there with Windows Defender Firewall: allow inbound TCP 443, and TCP 80 as well
while the certificate is `public`.

**Reading the proxy's view of clients.** Reviewers' PCs reach the proxy with their real LAN
addresses, but a request made from the host itself reaches the proxy from `172.30.250.1` — the
docker gateway address, not `127.0.0.1` — so the access log and any 403 troubleshooting look
different from the host than from a client PC. The shipped default ranges already cover
`172.30.250.1`.

## Network folders

The **watched folder** (where a scanner drops claim PDFs) and the **HIPAA Suite export folder**
(where approved claims' import files go) are both chosen in Administration with **Browse…**.
You do not edit the compose file, reinstall or restart to point either at a file server. There
are three ways to give the portal a folder, and the same three apply on every kind of install:

| Option | Use it when | What you do |
|---|---|---|
| **1. A folder on the portal's own machine** | The scanner writes to a disk the portal machine holds | Pick the folder in Browse… (for example `C:\scans` on the Windows installer). Nothing is stored. |
| **2. A folder the host already mounted** | Your IT team mounts the share on the host and you would rather not store a password in the portal | Pick it from the **mounted folders** shortcuts in Browse…. On Docker the folder must be mounted into the container in `docker-compose.yml` first, and you pick the container-side path. Nothing is stored. |
| **3. A network share with a sign-in** | The scans live on a file server and you can give the portal an account that can open the share | In Browse… choose **Network…**, type the server name once (`\\fileserver`), then pick the share, or type `\\fileserver\share` straight into the folder box. When the portal asks, enter a username and password for an account that can open the share, then press **Test folder** (watched folder card) or **Test** (export folder card) to check it. The portal then connects to the share itself. |

Option 3 works on Docker (Linux or Windows) and on the Windows installer alike, because the
portal reaches the file server itself rather than relying on the host. One sign-in covers every
folder on that share, so the watched and export folders can share it. Use a dedicated account
with read and write access to just that share.

**What each install can see on its own:**

| Install | Without a sign-in | Notes |
|---|---|---|
| Windows installer (service) | Local drives such as `C:\`. Also a `\\server\share` the file server grants to this computer's account, on a domain-joined host: Browse… names the exact account to ask your IT team for | A mapped drive letter like `Z:` belongs to your own login and is invisible to the service. Enter the share's `\\server\share` address instead (`net use` in Command Prompt lists what `Z:` maps to). |
| Docker Desktop on Windows | Only folders mounted into the container in `docker-compose.yml` | `C:\` paths are not visible inside the container. Use option 2 or 3. |
| Docker on Linux | Only folders mounted into the container in `docker-compose.yml` | Use option 2 or 3. |

**Requirements and limits**

- The file server must speak **SMB 3** (Windows Server 2012 or later, current Samba and most
  current NAS) with **encryption** available. The portal signs every connection and encrypts it;
  a server that cannot is refused with "The server cannot encrypt the connection" instead of
  being used in the clear. Only for an older NAS that cannot be upgraded, an administrator can
  turn on the setting **Allow unencrypted network shares**. Claim files then cross the network
  signed but not encrypted, and both folder cards show a warning for as long as it is on.
- On the Docker images the sign-in uses NTLM. A domain that has switched NTLM off needs option 1
  or 2 instead. The Windows installer negotiates Kerberos or NTLM itself.
- The share cannot be on the portal's own machine; use the local folder path. The portal's own
  data folder cannot be moved onto a share.
- Passwords are stored encrypted with the `PORTAL_SECRET_KEY` in `portal.env` and are never shown
  again. If you change that key, or reset the portal's data, sign in to each share once more
  (Browse… asks for it).
- If the portal says it cannot find or reach the server, check the server name and that TCP port
  445 is open from the portal machine. If **Browse…** cannot list a server's shares, type
  `\\server\share` yourself.

## If the install stops

Nothing is written, started or changed unless the installer says so. It ends with one of:

| Exit | Meaning | What to do |
|---|---|---|
| 1 | Could not write `portal.env` / `data/portal.lic`, or the portal did not come up, or the administrator could not be created or bound | Check that you can write in this folder and that `data/` is not owned by another user. If the portal started but has no administrator, run the command(s) the installer printed — do not re-run the installer. |
| 2 | Something was missing or an answer was rejected — Docker not installed or not running, the wrong folder, a bad AWS region, a licence that did not parse, or the compose plugin could not be put in place | The message names it and the one command that fixes it. Fix, then run the installer again. |
| 3 | `portal.env` exists: this host is already installed | Use `update.sh` / `update.ps1`. |
| 4 | The licence terms were not accepted | Nothing was written. Run the installer again and type `ACCEPT`. |
| 2 | `port 80 is already in use by another container` (or `port 443`) — the proxy publishes both, and another container already holds one | `docker ps` shows which container; stop it or remove its port binding, then run the installer again. If the host must keep that service, answer `none` at the HTTPS question and terminate TLS yourself. |
| 1 | `the HTTPS proxy did not come up` | `docker compose --env-file portal.env logs proxy`. If the log says a port is already in use, a non-Docker service on the host (a web server, an appliance agent) holds 80 or 443 — stop it or answer `none` and re-run. |

Three exit-2 messages are worth knowing in advance, all from the compose-plugin step on Linux:

- *"cannot create …/cli-plugins"* — a root-owned `~/.docker`, usually left by an earlier
  `sudo docker`. The message gives the `chown` that fixes it.
- *"wrong architecture: the image is … this host is …"* — the image is built for another CPU.
  Ask us for a build that matches.
- *"neither DOCKER_CONFIG nor HOME is set"* — the shell has no home directory, so there is
  nowhere Docker looks for a plugin. Re-run with `HOME` set.

### Windows native preflight

Every check below runs inside the setup wizard, and stops it on a blocker with the message and
fix in plain English on the Ready or Install page. The same checks are also available directly:
`install.ps1 -CheckOnly` (and the checks `update.ps1` repeats) print one line per check, then on
any failure a message and the one fix, and exit. Nothing is written until every check passes,
with one exception: a real install (not `-CheckOnly`) on a host without the VC++ 2015–2022 x64
runtime first installs the bundled one, because the Python self-test needs it. It runs only from
a bundle folder that passes the location check, with a hash matching the bundle manifest and a
Microsoft signature.

| Exit | Check fails with | Fix |
|---|---|---|
| 2 | `bundle-integrity`: `manifest.cms1500.json` is missing, empty, or files do not match it | Delete the folder, check the zip's hash against the separately sent `.sha256`, unpack again. |
| 2 | `bundle-location`: the unpacked folder is writable by a standard user | Unpack under a folder only Administrators can write. |
| 2 | `os`: `<Caption> build <n> is not supported` | Use 64-bit Windows Server 2022 (build 20348+) or Windows 11 (build 22000+). |
| 2 | `admin`: this console is not elevated | `Start-Process powershell -Verb RunAs` |
| 2 | `ports`: port 80 or 443 is held by HTTP.sys (IIS, WinRM or another Windows web service) | `netsh http show servicestate`, then stop the service it names (e.g. `Stop-Service W3SVC`). |
| 2 | `ports`: port 80 or 443 is held by another process | `Stop-Process -Id <pid>`, then free the port. |
| 2 | `egress`: Textract is not reachable over HTTPS | `Test-NetConnection <host> -Port 443`; allow outbound 443 to it. |
| 2 | `disk`: the install or data folder is a UNC path, not a local fixed disk, not NTFS, or has too little free space | Choose a folder on a local NTFS volume, with enough free space, via `-InstallRoot` / `-DataRoot`. |
| 2 | `bitlocker`: the data volume is not BitLocker-protected | `Enable-BitLocker -MountPoint <drive> -RecoveryPasswordProtector`, or re-run with `-AcceptUnencryptedDataVolume` if the disk is encrypted below Windows. |
| 2 | `service-account`: `-ServiceAccount` does not resolve to an account | Create the account first, or omit the flag to use the built-in virtual account. |
| 2 | `firewall`: Group Policy ignores local firewall rules | Ask your domain administrator for a GPO rule allowing inbound TCP 443 (and 80). |
| 2 | `firewall`: the inbound rule for TCP 80,443 is missing (`update.ps1` only) | `New-NetFirewallRule -DisplayName 'CMS-1500 Review Portal (HTTPS proxy)' -Direction Inbound -Protocol TCP -LocalPort 80,443 -Action Allow` |
| 2 | `vcredist`: the VC++ 2015–2022 x64 runtime is missing and the bundle has no installer for it, or the bundled installer failed its location, hash or signature check or exited with an error | Install the Microsoft Visual C++ 2015-2022 x64 runtime, then run the install again. Under `-CheckOnly` a missing runtime with the bundled installer present is a `WARN`: the install adds it. |
| 2 | `media-foundation`: `Server-Media-Foundation` is not installed (Server SKUs only) | `Install-WindowsFeature Server-Media-Foundation`, then restart and re-run. |
| 2 | `data-root-path`: the data folder is a UNC path, a mapped drive, or too long for Windows' 260-character path limit | Choose a shorter, local `-DataRoot`. |
| 2 | `python-selftest` / `tesseract-selftest`: the bundled interpreter or Tesseract is missing, or its self-test failed | Add the exclusion paths the antivirus check printed to your endpoint protection, unpack the zip again, and re-run. A failed Python self-test naming a `cv2` import means the `vcredist` or `media-foundation` fix above instead. |
| 2 | No install folder given on a redirected (non-interactive) console | Run the installer interactively, or pass `-InstallRoot` and `-AllowedRanges` as flags. |
| 1 | The portal did not come up | `<InstallRoot>\logs\portal\cms1500-portal.out.log` and `.err.log` |
| 1 | (update) `<version> did not come up`; the host is put back on the version it ran before, automatically | `<InstallRoot>\logs\` — the failed version stays on disk for us to look at. |
| 3 | This host already holds an installed portal | Use `.\update.ps1` instead. |

**Warning, not a failure:** `bedrock-runtime…` is not reachable — the install continues. Allow
outbound TCP 443 to that host before switching on the vision second pass; the Administration
screen shows the same notice until it is reachable.

## Updating

Once we announce a version, it appears on the Administration screen's **Updates** tab, on Docker
and Windows native installs alike. Administrators also see a banner, a badge on the tab and a
notice in the bell. The tab shows the release notes; an administrator clicks
**Update to <version> now**, or **Schedule for…** a time of their choosing. The portal backs up
its database first, warns everyone signed in shortly before it restarts, and is back within a few
minutes. Going back to an older version is not offered there: see **Rollback** below (Docker) or
the Start menu's **Roll back to previous version** (Windows native).

Two settings on the same tab:

- **Notify recipients** — email addresses, comma-separated (up to 10), that are emailed when a
  new version is announced and when an update succeeds, fails or is skipped. Blank sends no mail;
  every administrator still gets the bell notice. If the portal has no mail server of its own
  configured, the list is sent to us with the daily licence check-in, for release emails only.
- **Auto-update** — off by default. When on, each newly announced version is applied unattended
  at **Auto-update time** (24-hour, the portal server's own clock; default 02:00). The portal
  restarts, so anyone signed in at that time is interrupted.

**Windows native downloads.** A native install downloads the new version's zip itself, from
Amazon S3 (`*.s3.amazonaws.com` — see **Requirements**), and checks its fingerprint
before installing. Each download is available for 14 days after we publish a version, and the
Updates tab shows the days remaining; a reminder goes out three days before it ends. After that,
ask us for a fresh copy and update by hand (below). Docker installs pull the image and do not
expire.

### The update watcher

The portal cannot restart itself, so a small watcher on the host picks up the request every
minute and runs the update, including the backup:

- **Linux (Docker):** one line in your own crontab, running `update_watcher.sh` as you — never
  root.
- **Windows (Docker Desktop):** one scheduled task, `CMS1500 Portal Update Watcher`, running
  `update_watcher.ps1` as you while you are signed in (Docker Desktop runs only then too).
- **Windows native:** one scheduled task, `CMS-1500 portal update watcher`, running
  `<InstallRoot>\scripts\update_watcher.ps1` as `SYSTEM`, because an update stops and starts
  services.

Every install sets it up as its last step, and every update that comes up healthy puts it back.
A host whose `cron` or Task Scheduler refuses still installs and updates normally: the script
prints a warning and the command to retry. The Updates tab says when the watcher is not running
and prints the command that starts it.

**Setting it up once, where the Updates tab says it is missing.**

*Docker, installed before the Updates tab existed.* This folder has no watcher scripts yet, and
its `update.sh` / `update.ps1` predate the watcher, so updating with them does not add it. After
updating to a version that has the Updates tab, copy the scripts out of the running portal image
once, then install the watcher. Linux:

    docker compose --env-file portal.env cp portal:/opt/bundle/. ./ && sh install_watcher.sh

Windows (PowerShell), two commands:

    docker compose --env-file portal.env cp portal:/opt/bundle/. ./
    .\install_watcher.ps1

This also refreshes `update.sh` and `update.ps1`, so every later update keeps the watcher.

An update replaces the portal, never the scripts in this folder. When our release notes say the
scripts changed, run the same command once after updating.

*Docker, any other host.* From this folder: `sh install_watcher.sh` (Linux) or
`.\install_watcher.ps1` (Windows).

*Windows native.* The setup exe and `Update.cmd` register it with every update, so a PC installed
before the Updates tab existed gains it with its next update. If it is still missing, fix the
cause the warning named, then run this from an elevated PowerShell (re-running `Update.cmd` does
not help: it refuses the version already installed):

    & '<InstallRoot>\scripts\register_update_watcher.ps1'

**Removing it lasts only until the next update:** it turns in-app updates off, but every update
that comes up healthy installs it again, on every install path, so run the removal again after
each one.

    sh install_watcher.sh --remove        # Linux (Docker)
    .\install_watcher.ps1 -Remove         # Windows (Docker Desktop)

Windows native, from an elevated PowerShell:

    Unregister-ScheduledTask -TaskName 'CMS-1500 portal update watcher' -Confirm:$false

Uninstalling a Windows native install removes it too.

### Updating by hand

The fallback for a host whose watcher cannot run, a Windows download that has expired, or a host
that cannot reach our licence server and so never sees an announcement.

**Docker.** On the host, in this folder:

    sh update.sh <version>          # Linux
    .\update.ps1 -Version <version> # Windows

If we sent you `portal-<version>.tar`, leave it in this folder and run exactly the same
command: the update loads it instead of pulling.

The script backs up the database to `data/backups/`, pulls the image, checks it, sets the new
version in `portal.env`, restarts, and waits for the health check. Downtime is under a minute. The host needs
no `curl`: the health check runs inside the container.

When our licence server announced that version, the script compares the image it pulled with the
fingerprint in the signed announcement. On a mismatch it changes nothing and ends with exit code
8: contact us. "was not checked against a signed release" means there was nothing to compare: the
host cannot reach our licence server, you installed from a `.tar` file, or the installed version is
from before this check. The update goes ahead.

On Windows, `update.ps1` also makes this folder private to you, SYSTEM and Administrators, plus the
folder's owner if that is not you. The first update that does this checks every file, which takes
longer the more claims you have; later updates check the main folders only. Anything still open to
every user is printed as a warning with the command that closes it. An account that could read the folder only because every user could, such as a backup agent's, loses that
access; give it back with
`icacls "<this folder>" /grant "<account>:(OI)(CI)RX"`.

**The account the portal runs as.** Inside the container the portal runs as the account that owns
`data/` on the host, not as root, and at each start it takes over files in `data/` that root owns.
The first start after updating from an older version takes longer the more claims you have. If the
portal cannot do its work that way, usually because of a folder you mounted into the container that
only root can use, it keeps running as root and
`docker compose --env-file portal.env logs portal` says why on the line starting `container_start:`.
Make that folder usable by the account that owns `data/`, then restart the portal.

**Offline (`.tar`) hosts.** Put the file we send you in this folder and name it in the command.
The version comes first:

    sh update.sh <version> --tarball portal-<version>.tar          # Linux
    .\update.ps1 -Version <version> -Tarball portal-<version>.tar  # Windows

The script then loads that file instead of pulling, and nothing contacts the registry. It checks
the file is there before it backs anything up, so a mistyped name costs you nothing. With the
watcher installed, you can instead type the version on the Updates tab, with
`portal-<version>.tar` in this folder.

**Windows native.** Run the new `CMS1500-Setup-<version>.exe`: it detects the existing install
and updates it (see **Windows native install**, step 5). A site that blocks unsigned executables
double-clicks `Update.cmd` in the unpacked zip instead. Use the Start menu's
**Roll back to previous version** and **Back up now**; **Rollback** and **Backups** below are the
Docker path.

## Rollback

The previous image is still on the host. Set `PORTAL_VERSION` in `portal.env` back to the old
version and run:

    docker compose --env-file portal.env up -d

The backup the update took first is in `data/backups/`. Talk to us before restoring one — put
the old version back first, and we will walk you through the rest.

**Going back past the release that split Boxes 1 and 3** (Docker or Windows native, including an
update that put the old version back by itself): the old version cannot read the new Extraction
fields lists, so it reads every box and requires only the default ones. Before processing more
claims, open Administration → Extraction fields, set your choices again and save. After you next
update, check there that Box 1 is still ticked Required.

## Backups

The portal schedules none of this itself. Set up these four jobs on the host (cron on Linux, Task
Scheduler on Windows), each run from this folder, and have someone look at the results. For a
Windows native install, the commands are at the end of **Windows native install**.

| When | Job | Command, after `docker compose --env-file portal.env exec -T portal` |
|---|---|---|
| Nightly | Database backup | `python -P -m dev_tools.db_backup --db /data/runtime/review_portal/review_portal.db --out /data/backups --keep 14` |
| Nightly | Audit trail check | `python -P -m dev_tools.audit_pack --db /data/runtime/review_portal/review_portal.db --verify-only` |
| Weekly | Audit pack | `python -P -m dev_tools.audit_pack --db /data/runtime/review_portal/review_portal.db --out /data/backups` |
| Monthly | Retention | `python -P -m dev_tools.retention_job --db /data/runtime/review_portal/review_portal.db --execute` |

For example, the nightly backup in a Linux crontab:

    30 1 * * * cd /opt/cms1500 && docker compose --env-file portal.env exec -T portal python -P -m dev_tools.db_backup --db /data/runtime/review_portal/review_portal.db --out /data/backups --keep 14

A job that ends with a non-zero exit code needs a person. Exit 2 from the audit trail check means
the trail was altered or could not be read: contact us before the next update.

**Copy these off the host, to encrypted storage you control, every night after the backup.** They
contain patient data and the portal's secrets, and nothing here ships a copy for you:

- **The whole `data/` folder**, not only `data/backups/`. The database backup holds no claim files:
  the PDFs, page images and extracted fields are in `data/processed_claims/` and
  `data/pending_claims/`, and a restored database without them opens claims that have nothing in
  them. To restore, use the newest file in `data/backups/`, never the copied
  `data/runtime/review_portal/review_portal.db`, which was in use while it was copied.
- **`portal.env`**. Without its `PORTAL_SECRET_KEY`, a restored portal cannot read its stored AWS
  key and network-folder passwords.

`data/backups/` belongs to the user who owns `data/`, so you can copy it with your own account;
each file is readable by that user alone (mode `0600`). If your account is refused another file in
`data/`, copy with `sudo`. The folder after `--out` must be a real folder, not a link to one.

**Keep every weekly audit pack for six years, off this host.** The pack
(`auditor-pack-….zip`) is a copy of the audit trail that nobody with access to this host can
change afterwards. It names claims and users, so store it like the backups. `--keep 14` deletes old
database backups only, never packs: remove a pack from `data/backups/` once it is safely off the
host.

**What the retention job removes.** It follows these settings on the Administration screen:

- **Field-change retention** (30 days unless you change it): the old and new values of each
  corrected field. Who changed which field, and when, stays.
- **Default retention** (365 days): the raw text read from each claim page, drafted rejection
  emails, and bell notices.
- **Delete finished claims** (off until you turn it on): the files, export packages and patient
  values of claims exported or rejected longer ago than **Finished claim retention (days)** (2555
  days, never less than 365). The claim's row, its decisions and its history stay. Claims still in
  work, and approved claims never exported, are never deleted.

It never deletes the audit trail, and removed values and files cannot be brought back except from a
backup. "vacuum skipped" is normal while the portal is running. Off-host copies, old database
backups and files in the watched folder's `_processed/` stay until you delete them under your own
policy.

Before you turn on **Delete finished claims**, contact us, set the days to your state's and payers'
record-keeping rule, and check that the host's clock is right: a clock that is years ahead makes
claims look old enough to delete. Then run the job once without `--execute`. That run changes
nothing: the `finished claims:` line says how many claims would go, and it lists every claim the
job would leave alone.

| Listed as | Meaning | Do |
|---|---|---|
| `held:` | the claim's folder is not where the database says, or records another decision | nothing is deleted; put the folder right, or contact us |
| `recorded elsewhere:` | the claims were stored under another folder than the one the job looked in | run the job against the folder the portal uses |
| `disputed:` | an earlier run on another copy of the database marked these files | contact us |
| `missing:` | the claim's files are nowhere | check that every disk and folder is connected, then contact us |

The job ends with exit code 1 when it kept something it could not safely delete. Never empty
`data/processed_claims/_retention/` yourself: it can hold files of a claim that was kept.

## Licence

The Administration screen shows who the portal is licensed to, the expiry date, and seats in use.

- Expiry: a banner appears when the licence has expired. You have 30 days of normal use to install a renewal. After that the portal refuses claim work until a renewed `portal.lic` is uploaded on the Administration screen, or copied over `data/portal.lic` and the container restarted.
- Seats: the number of active user accounts. Deactivate an account to free a seat. Some licences have no seat cap; the Administration screen then reads "unlimited seats".
- Maintenance date: versions released after it will not start. Renew maintenance to receive updates.
- Check-in: once a day the portal sends its licence id, an anonymous install id, its version number, and which licence terms version was accepted to our licence server. If you filled in **Notify recipients** and the portal does not send email through your own mail server, it also sends those email addresses, which we use only to email you about releases; leave the list blank to send none. No patient information, claim data or any other user details are ever sent. If the server is unreachable the portal keeps working. Answering `n` at the check-in prompt, or emptying `LICENSE_SERVER_URL` in `portal.env`, switches it off.
- `LICENSE_MODE` stays unset in a customer installation: the portal must always run licensed. (`off` exists for developer machines only and is not a supported customer configuration.)
- Terms: `LICENSE.md` in this folder is the licence terms text. The first administrator to sign in accepts them once; a release that changes the terms (a new `Version` line in `LICENSE.md`) asks an administrator to accept again before anyone can use the portal.

## Manual install

An air-gapped or scripted site that cannot run the installer does the same steps by hand. Read
`LICENSE.md` first: installing the portal accepts those terms either way.

1. Put this folder on the host, for example `/opt/cms1500`.
2. `cp portal.env.template portal.env`, then edit it:
   - `PORTAL_VERSION=<version>` — the template ships an old value and Compose uses it literally.
   - `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`.
   - `PORTAL_SECRET_KEY` — `openssl rand -base64 32`. Required if you plan to enter the AWS keys
     on the Administration screen instead; harmless otherwise. Never change it afterwards.
   - `AUTH_MODE`, plus `ENTRA_CLIENT_ID`, `ENTRA_TENANT_ID` and `ENTRA_REDIRECT_URI` for `entra`.
   - The HTTPS proxy, five keys together — set them to start the same proxy the installer would:
     `COMPOSE_PROFILES=tls`, `PORTAL_HOSTNAME` (the DNS name users type),
     `PORTAL_TLS_MODE` (`internal`, `public` or `files`), `PORTAL_ALLOWED_RANGES`
     (space-separated CIDRs; on Windows leave the template's `0.0.0.0/0 ::/0` — Docker Desktop
     NATs every client to one address — and use the Windows firewall), and
     `FORWARDED_ALLOW_IPS`, which must equal `PROXY_IP` (`172.30.250.6` in the template). Leave
     `COMPOSE_PROFILES` empty and skip the rest to install without the proxy and terminate TLS
     yourself. `files` mode also needs `certs/fullchain.pem` and `certs/privkey.pem` in `certs/`
     before the proxy starts (step 6).
   Keep the file readable only by you: `chmod 600 portal.env`.
3. `mkdir data`. Copy the licence out of your onboarding email — everything between the two marker lines, but not the marker lines themselves — and save it as `data/portal.lic`.
4. Registry: `docker login ghcr.io` with the credentials we sent you, then
   `docker pull ghcr.io/sofortune81/cms1500-portal:<version>`. Tarball: `docker load -i portal-<version>.tar`.
5. If `docker compose version` fails, this host has no Compose plugin. Either install your
   distribution's package (`sudo apt-get install docker-compose-plugin`), or take the copy
   inside the portal image, which needs no network:

       mkdir -p ~/.docker/cli-plugins
       CID=$(docker create ghcr.io/sofortune81/cms1500-portal:<version>)
       docker cp $CID:/opt/compose/docker-compose ~/.docker/cli-plugins/docker-compose
       docker rm -f $CID
       chmod +x ~/.docker/cli-plugins/docker-compose
       docker compose version

   The plugin belongs to the user who ran those commands. If you run Docker under `sudo`, run
   them under `sudo` too, so the copy lands in root's home where root's docker will look.
6. `docker compose --env-file portal.env up -d`

   Every Compose command needs `--env-file portal.env`. Without it Compose cannot fill in the
   image name and fails with "invalid reference format".
7. `curl http://127.0.0.1:8000/health` returns `{"status":"ok"}`. With the proxy on, the portal
   is also reachable at `https://<hostname>` from a client PC. In `internal` mode the root
   certificate appears at `caddy-data/caddy/pki/authorities/local/root.crt` once the proxy has
   run — import it on each client as in **TLS** above.
8. Create the first administrator and keep the activation token it prints:

       docker compose --env-file portal.env exec -T portal python -P -m dev_tools.portal_user_admin \
         --db /data/runtime/review_portal/review_portal.db create <id> "<Name>" --role admin

   With `AUTH_MODE=entra`, ignore that token and run this second command as well, before that
   person signs in:

       docker compose --env-file portal.env exec -T portal python -P -m dev_tools.portal_user_admin \
         --db /data/runtime/review_portal/review_portal.db set-upn <id> <name@your-domain>

9. Sign in at `https://<hostname>/app` as in **First install**, step 10.

## Getting help

Send us the output of `docker compose --env-file portal.env logs --tail 200 portal` and, when
the HTTPS proxy is on, `docker compose --env-file portal.env logs --tail 200 proxy`. The logs hold
no claim fields or images. The portal log can still name a claim, and a claim is named after the
file you uploaded. If your file names include patient names, tell us before you send it, and never
send logs by ordinary email.
