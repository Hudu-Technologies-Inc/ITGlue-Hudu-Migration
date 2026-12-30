
# [ITGlue Hudu Migration (*Hudu Technologies Official Fork*)](https://github.com/Hudu-Technologies-Inc/ITGlue-Hudu-Migration)

**Hudu-Technologies-Inc/ITGlue-Hudu-Migration**

> [!NOTE]
> This is the Hudu Technologies Fork of an amazing open-source project.
>
>The original project was started by Luke Whitelock and often being maintained by Mendy Green and community contributors. This fork is tested for and intended to be used with the very newest Hudu versions. It includes some features that may not (yet) be present in the main repo, [here](https://github.com/lwhitelock/ITGlue-Hudu-Migration). It also includes a more rigid minimum Hudu version requirement.

> [!CAUTION]
> **Please Read this entire document before you begin**

# Getting Started
You'll want to make sure your Hudu instance is prepared for migration and that the machine you use to run this migration (executable or PowerShell) is also properly prepared.

> [!IMPORTANT]
> **Increase your Hudu API rate limit before starting the migration** [use these instructions](#increase-hudu-rate-limit) to avoid significantly longer migration times. Self-hosted users should increase their rate limit using the instructions in the Prerequisites section below, while Hudu-hosted users should [contact Hudu Support Via Web](https://support.hudu.com/hc/en-us/requests/new) or [Email support@hudu.com](mailto:support@hudu.com) to request a temporary rate limit increase.

> [!CAUTION]
> Depending on the size of your ITGlue instance, the migration script can take thirty minutes or several hours to run (we've seen it take as long as 24 hours). As such, it's highly recommended to run the migration script on a Windows Server or a machine that has ***Windows Update and Sleep [temporarily] disabled***


> [!IMPORTANT]
> You must be on the ITGlue **Enterprise Plan** (or a legacy plan with API Access) to be able to run the migration.

## Windows executable (recommended)

**This is how most people run the migration.** The repository includes the Windows launcher **`ITGlue-Hudu-Migration-GUI.exe`**. It prepares an environment file from the form you fill out, then runs the main PowerShell script from your selected repository folder.

<img width="1248" height="1066" alt="H83uf1uxHZ2OZnqzbyMXl (1)" src="https://github.com/user-attachments/assets/09386a13-79ab-4da2-8f46-cd121da5b5f0" /> <img width="1244" height="1192" alt="u8AsTcss0nzSAjYT5tXzc (1)" src="https://github.com/user-attachments/assets/eeb70697-89cc-4666-99cb-d7f46133600c" />


- **How to run:** Clone or download the repository and run **`ITGlue-Hudu-Migration-GUI.exe`** (double-click or from a terminal). Select the repository folder containing the migration scripts. You still need ITGlue and Hudu API keys, a compatible Hudu instance, and either automated export access or an existing ITGlue export--work through **What you'll need** and **Prerequisites** later in this document before you start.
- **Settings:** Full initialization saves `settings\settings.json`, `logs`, and `errors` in a fresh debug folder. It honors an unused absolute debug-folder path from the launcher, or generates a unique timestamped folder when none is supplied.
- **Use PowerShell instead** if you rely on a customized **`environ.example`**, want full session control over variables, or need to manually invoke post-run scripts such as **`Get-MissingRelations.ps1`**, **`Move-AssetsToNewLayout.ps1`**, **`Add-HuduAttachmentsViaAPI.ps1`**, or **`Replace-HuduBase64Images.ps1`** -note, these are ran as part of the main script and are always ran, so you likely wont need to consider post-run scripts.

## What the script does migrate:
- Companies
- Contacts
- Locations
- Configurations
- Domains/websites
- Flexible Asset Layouts
- Flexible Assets
- Documents with folder structure
- Passwords (with OTP codes)
- IP Addresses / Networks
- Document Links
- Password folders (flattened to single-level)
- ! Checklists / checklist templates (optional, JWT): imported as **Hudu procedures/processes**; add users to Hudu first so checklist assignees can be matched where possible

Items marked with **!** require **JWT** authentication (ITGlue session token from your browser) and are intended for advanced users. Extracting a JWT requires web access and your browser’s developer tools. If you are unsure, skip these options.

New contact layouts use native Email and Phone fields, both visible in the asset list.
Email selection prefers the ITGlue primary email, then the first nonempty email.
Phone selection prefers Direct, then Work, then other labels; within each preference,
primary wins, followed by source order. Existing ITGlue notes and additional labeled
emails/phones are preserved in the rich-text Notes field with `mailto:`/`tel:` links.
Phone extensions are included in Notes, including the selected phone's extension.
Existing layouts and already migrated contacts are not retroactively converted;
completed contact phases are still skipped when resuming a migration.

Number, percentage, and currency fields use decimal strings
and version-aware validation. See [numeric field mapping and validation](docs/NumberFields.md)
for currency overrides, manual-review behavior, and HuduAPI module recommendations.

## What the script does not migrate:
- Permissions (Folders, Companies, Passwords, KBs, etc.) for safety reasons*
- share links- you'll have to manually enable those on the Hudu side for safety reasons*

*an article placed in Central KB for shared articles and itglue objects conditional access policies. It contains links to objects and articles on both sides for easy evaluation. A platform migration is an ideal time to re-evaluate access policies and some companies have shared items they didnt realize are shared.


## What you'll need
- An ITGlue API Key with password access (API access is generally limited to the Enterprise plan)
- Your IT Glue API URL
- A Hudu instance (either self-hosted or cloud hosted)
- A Hudu API Key
- Your Hudu URL
- A full export of your IT Glue tenant, prepared automatically by the migration or manually if you prefer. It's recommended to put a halt on IT Glue data updates once you initiate an export.

# My ITGlue URL?

If you are using a custom domain for your ITglue instance, be sure to use that for your itglue url when asked or filling out environment variables in GUI or file.

Both `ITGAPIEndpoint` and `ITGURL` can be omitted, set to `$null`, or left blank. Initialization validates the API region through organizations, then derives the tenant URL from a contact's `attributes.resource-url`, keeping only the scheme and host. If contacts are unavailable or provide no usable resource URL, locations are checked next. Resolved settings are saved before starting exports. A supplied tenant URL is preserved. If neither contacts nor locations provide a usable resource URL, interactive runs ask for the tenant URL; unattended runs require `ITGURL` to be supplied.

If a supplied API region returns **401** or an unusable response, the script checks the other official regions (North America, Europe, and Australia) and saves an endpoint that accepts your key. If every region rejects the key, verify that the key is correct and active. A **403** in the first region checked stops with IP Access Control guidance. If no region can be validated, the error identifies the attempted endpoints and their responses. Authentication and region validation failures are reported separately from missing Password Access.

# Prerequisites -  ***Hudu Instance***

It's recommended to have a fresh Hudu install with no integrations setup. You'll want to sync things like companies and contacts from your PSA and configurations from your RMM **after** the migration is completed. Don’t setup any custom Asset Layouts and let the migration create the initial assets.

If you have existing asset layouts in Hudu, rename them (for example suffix `"-original"`) before you begin, or use a **layout prefix** in the migration prompts so new ITGlue layouts do not collide with existing Hudu layouts. For newer versions of Hudu, it is recommended that if you are signing in for the first time, to click 'skip setup'

<img width="1135" height="696" alt="image" src="https://github.com/user-attachments/assets/8a9b7e01-8de6-479a-b5de-6e23afdfa470" />

If you've already elected to run through setup, that is fine, but you will need to clear out any asset layouts created as a result. It is slightly easier to 'skip setup' in the first place, but either way is fine, as long as you are using a layout prefix for your migration or (ideally) you've cleaned out any existing layouts before running. (removal pictured below)

<img width="2784" height="1742" alt="image" src="https://github.com/user-attachments/assets/899a777f-c9a5-458a-a1c6-9a9c1fb21cf5" />

> [!IMPORTANT]
> Before Starting, **make sure that any core feature that you want to migrate objects for is enabled.**
> ***Talk to your administrator if you are not authorized to check this or ensure they are turned on.***

If a core feature is configured for migration but not turned on / enabled in Hudu, the process will notify you in the console window and exit early.

<img width="1161" height="1169" alt="image" src="https://github.com/user-attachments/assets/a5378e14-43fd-45d3-b094-7da96b4adffe" />


**1. Make sure you are on a known-compatible Hudu version**

This fork requires **Hudu `2.48.0` or newer**. Versions **`2.37.0`** and **`2.44.1`-`2.44.3`** are blocked. Upgrade self-hosted instances before running the migration.

<a name="increase-hudu-rate-limit"></a>

**2. Make sure Hudu's ratelimit has been increased**

If you're self hosted, It's best to set ratelimit to be high. To do so, you can add this to your .env file and perform a docker compose down/up. If you're Cloud/Hudu hosted, the script will automatically wait if it hits the rate limit and will continue automatically, although this can add quite a bit of time!

***~$*** ```echo "RATE_LIMIT_REQUESTS=9999999" >> ~/hudu2/.env```
Contact Hudu support [support@hudu.com](support@hudu.com) and we can increase your ratelimit for you.

**3 (optional).** If you're just starting out of Hudu and don't have any important data in Hudu, it's best to start with a fresh instance.

  **Self-hosted reset:**

***~$*** ```cd ~/hudu2/ && docker compose down --volumes && docker compose up -d```

  **Cloud-hosted reset:** 
Contact Hudu support [support@hudu.com](support@hudu.com) and we can reset your instance for you. 

***Resetting your instance is completely optional and not necessary to complete the migration***

# Prerequisites - ***ITGlue Instance***

It's highly encouraged to perform a clean up of your IT Glue environment, such as removing any duplicate records and deleting any old data you don’t want to migrate.

Check that your Flexible Layouts don’t have any fields named the same thing on the same layout. For example, if you have two fields called Pre-Shared Key on the "Wireless" asset (One for primary one for guest), rename one of them to prevent script errors. 

ITGlue allows for more than one client to exist with the same Name but Hudu does not. Same-names will be suffixed with a -number to keep things unique. 

Company matching ignores case and trims/collapses whitespace (including nonbreaking
spaces), while preserving punctuation and accents. Hudu names are indexed once so
each IT Glue company uses a direct lookup. Duplicate source names receive distinct suffixes and match those
suffixed names on later runs. Ambiguous destination matches stop for resolution.
If company creation fails or returns no valid ID, the migration refreshes Hudu
companies once to recover an existing match; an unresolved failure stops before
recording that company as migrated.

Blank passwords in ITGlue will cause issues on import and cause the entire password to fail. 

Make sure the API Key you're using has password access, and that all passwords have values, if they're important.


## Data Export

The current migration flow can prepare the IT Glue export for you. If the configured `ITGlueExportPath` does not exist or is empty, the script will request a full-tenant export through the IT Glue API, wait for the download URL, download the ZIP, and extract it with 7-Zip before continuing.

Manual export still works as a legacy fallback. See [Addendum - Manual Export Legacy](#addendum---manual-export-legacy).

## API Keys

### ITGlue API Key

1. Log into ITGlue as a Super Admin, navigate to the Admin center, and click the "API keys" tab at the top.
2. You want to create a new key (+) and be sure to check off "Password Access"
3. Store the API key in a safe place as ITGlue will only show you the key once. 

Initialization automatically removes copy/paste artifacts from ITGlue keys, including whitespace, line breaks, zero-width characters, and copied quotes. `Normalize-ITGlueAPIKey` preserves ASCII letters, digits, `.`, `_`, and `-`, and warns with only the number of characters removed. Keys loaded from saved settings are also cleaned and saved encrypted in the active run's settings. Cleanup cannot repair an incorrect or revoked key; verify the API endpoint matches your ITGlue region if authentication still fails.

<img width="750" alt="IT_Glue_Migration_Guide" src="https://github.com/user-attachments/assets/f1f4868a-760f-46e2-ac94-cabf08146991" />

### Hudu API Key

1. Log into your Hudu tenant as a Super Admin
2. Go to Admin>API Keys
3. Click "+ New API Key"
4. Select "Full access" Radio Button
5. Check View passwords, Delete data, and ***(future-use)*** Export Data
6. Click create
7. Store the API key in a safe place as Hudu will only show you the key once.

<img width="1114" height="1016" alt="image" src="https://github.com/user-attachments/assets/450e9107-3f78-4137-88b5-08ecd5da6ca9" />

## Prerequisites - ***Migration Script Setup***

1. **Ensure the machine you're running the migration from has PowerShell 7+**
You can [download newest powershell release here](https://github.com/powershell/powershell/releases)

> [!IMPORTANT]
> You must run the script using **PowerShell 7+** (`pwsh.exe`). It will _not_ run in **Windows PowerShell 5.x** (`powershell.exe`).
>
>*Currently, the script has only been tested on x86_64 Windows systems. Although Windows ARM, macOS, and Linux have PowerShell available to them, the script has not been tested on those Operating Systems and is not recommended as the script has a lot of dependencies*

2. Running the script

> [!IMPORTANT]
> Some important things to note about the migration:
> - The script will, for the most part, mirror Flexible Assets in ITGlue. The script ***will not merge asset layouts from ITGlue into ones in Hudu***. Because of this, the script prompts you to create a prefix for asset layouts coming from ITGlue. It's highly recommended to set up a prefix in the script (such as ITG-) as if there is an existing asset layout in Hudu, it will cause a collision and those asset layouts will be skipped.
> - The script will prompt you on what data types you would like to move (you don't have to migrate everything if you don't want to)
> - The script will prompt you to run the script unattended--it can take several hours for the script to run start-to-finish, so unattended mode allows you to set it to run autonomously. If you choose not to run unattended, it _does not_ time out, so you can "continue" the script at any time
> - By default, the lowest-level folders will be included in your articles migration. Previously, this was not the default behavior. To change this, you can set this variable to false `$IncludeIgnoredFirstArticleDirectory = $false` in your environment file
> - Your internal docs, by default will go into your Global KB. This is usually how to do things in Hudu. However, if you want to migrate internal documents into your internal company instead, set this variable to true `PlaceInternalDocsInInternalCompany = $true` in your environment file (inside the settings hashtable).

When `SplitConfigurations = $true` in the environment file's `$settings` hashtable, configurations are grouped into asset layouts by `configuration-type-kind` by default. Set `SplitConfigurationsByKind = $false` in that same hashtable to group by `configuration-type-name` instead. `SplitConfigurationsByKind` defaults to `$true` when omitted from environment files or saved settings, and has no effect when `SplitConfigurations = $false`.

Missing, empty, or whitespace values for the selected grouping property go into an `Uncategorized` layout with the configuration prefix (for example, `ITG-Uncategorized`). Preflight checks this fallback layout for collisions before import, and the configurations remain included in the migration.

Settings are saved to `settings\settings.json` inside the current run's debug folder. Saved settings include encrypted API keys, URLs, prefixes, and export paths. No settings file is automatically discovered in `%APPDATA%` or through old folder/path variables. To deliberately use a saved configuration as input for a new Full run, pass `-SettingsFile 'C:\path\settings.json'` to the main script; that input file is left unchanged.

1. Download/Clone the _entire_ repo into a folder on your computer.
2. Use Dot Sourcing to run the main file ". .\ITGlue-Hudu-Migration.ps1" from the path of where you extracted the ZIP file of the repo.
3. You'll be prompted for the initial setup and it will save the settings to a file.
4. Keep the run's debug folder for its saved configuration, migration logs, and any later helper work.

GUI, environment-file, and direct main-script launches all use Full initialization. To name a run yourself, supply an absolute `$debugFolder` in your environment file (for example, `$debugFolder = 'C:\Migrations\debug-acme'`) or use the GUI's debug-folder field. The folder must be unused; empty `settings`, `logs`, and `errors` directories prepared by the GUI are accepted. All output paths are derived from that folder, so retained child-path variables cannot redirect settings or logs elsewhere. Leave `$debugFolder = $null` to generate a unique timestamped folder. A bare main-script relaunch ignores the previous run's retained debug path and creates a fresh folder.

Before writing settings or initializing API modules, Full atomically creates `.hudu-migration-run.json` using the filesystem's create-only-if-absent operation. Only one process can claim the same folder. The marker records a run ID, process ID, and UTC creation time, without credentials. Full stops if the folder is already claimed or contains existing data. The marker remains after completion or interrupted startup; choose a new folder for another Full run. Lite can reopen the existing run without replacing its claim. Full uses the supplied launcher settings or the known current run's configuration and asks for missing values, without automatically reading unrelated saved profiles or overwriting previous migration logs.

`Add-HuduAttachmentsViaAPI.ps1` and `Get-MissingRelations.ps1` use Lite initialization when needed. Dot-sourced in the same invocation scope, they reuse that run's settings and matches. Run state is caller-owned; no global registry or parent-scope lookup selects another invocation's run. From another scope or terminal, select the run explicitly, for example `. .\Get-MissingRelations.ps1 -SettingsFile 'C:\path\debug-run\settings\settings.json'`. Without an active run in that scope or an explicit file, Lite stops before creating folders or initializing API modules. Lite does not download exports, refresh the HuduAPI checkout, or ask the Full migration-preference questions. Separate migrations can continue to use the existing shared HuduAPI checkout.

Flexible asset upload fields support both single-file objects and arrays of files, including saved assets in resumed runs. Resolution first uses the ITGlue `/files/<id>` value to find exported files such as `photos-upload-photos/40478374-IMG_1070.JPG`, even if the export renamed the original. Filename fallbacks search the asset's attachment folder, layout-and-field folder, layout folders, then the rest of the attachment/upload exports, using normalized names and byte sizes to rank matches. Equally likely files remain unresolved for review. The main migration's `created-UploadFields.json` and `created-UnresolvedUploadFields.json` contain one entry per file, keyed by Hudu asset ID, field name, and one-based file index; unresolved entries include the reason and any ambiguous candidate paths. Upload failures and oversized files do not prevent later files in the same field from being processed.

`ArticleBase.json` now preserves a `SourceImages` array containing each original image tag, its IDs, filenames, and zero-based position before HTML parsing or URL rewriting.

Numeric fields use source metadata and conservative monetary-label inference without field overrides. Currency labels without an explicit currency use the ITGlue datacenter default: USD for North America, EUR for Europe, and AUD for Australia, each with two decimal places. Explicit supported currency codes take precedence. Other currencies keep plain numeric storage when their precision is unknown. Numeric values accept scientific notation and unambiguous grouping or decimal separators; currency and percentage markers must match the destination field. Currency amounts are rounded to the destination precision, with midpoints rounded away from zero (for example, 12.345 becomes 12.35), and each changed amount produces a warning. Ambiguous formatting (such as a lone comma in 1,234), conflicting currency markers, overflow, and values outside destination bounds are recorded for manual review.


It's best to run the script via dot-sourcing a copy of **environ.example** that has been filled out (if you use the environ file, rename it to something like migration.ps1 -- make sure it has the .ps1 extension so you can run it!) or via dot-sourcing the main script. It's best to store the script somewhere easy to run such as C:\temp

**For example, all of the packaged scripts in the repo will automatically run if dot-sourcing from environ file, otherwise, you'll have to manually run them at the end:**

***main invocation***


```. .\migration.ps1``` (the modified environ.example file -- recommended) 

or

```. .\ITGlue-Hudu-Migration.ps1```

### Article link replacement performance

Article link replacement builds the image lookup once and uses up to eight local
workers, limited by processor count and `MigrationParallelismLimit`. Workers share
compact URL/image lookup tables and read local HTML only when scheduled. At most
one article per worker is running or buffered, in addition to the existing prepared
commit list. Replacement phases and article results retain their original order;
standalone media/photo creation and commit preparation still run on the parent thread.

To tune this independently of API commit workers, set
`$ArticleLinkReplacementThrottleLimit = 8` in your PowerShell session or environment
script before starting the migration. Accepted values are 1–32; use `1` for serial
processing with the same prebuilt lookups, or `2` for lower additional memory usage.
This override is a PowerShell variable, not a launcher or saved JSON setting.

Offline equivalence and failure checks: `pwsh -NoProfile -File tests/ArticleLinkReplacement.Tests.ps1`.
Add `-Benchmark` to time a synthetic workload against the serial repeated-lookup path.

Article-body preparation records image validation/conversion failures in
`ManualActions.json` and continues with the remaining images and articles. An
article whose HTML cannot be prepared is recorded in `ArticleErrors.json` and is
excluded from content commits. A resumed run checks each article's local HTML;
missing or empty caches are rebuilt from the IT Glue export using the existing
article IDs. Keep the original export available when resuming. Prepared articles
retain their local content and do not repeat image uploads.

Offline preparation/recovery checks: `pwsh -NoProfile -File tests/ArticleContentPreparation.Tests.ps1`.


# Advanced / Other Use Cases

## Live migration status in central KB

Once safety checks pass, the migration creates and pins a global article named **ITGlue Migration Status**. It updates as enabled stages start, showing the current task, stages completed in this run, elapsed time, and the existing approximate duration/completion estimate. Each update includes its timestamp and reminds users to keep integrations disabled and avoid editing data until the migration operator confirms it is safe.

The temporary notice is removed after wrap-up reports are published. If the migration is interrupted, the notice remains and is reused on the next run; same-named customer articles and unrelated global articles are preserved. Publication, pinning, and cleanup failures produce warnings without stopping migration processing. Elapsed time is a snapshot at the last stage update, not a continuously refreshed timer.

Offline status and lifecycle checks: `pwsh -NoProfile -File tests/MigrationStatus.Tests.ps1`.

## Company websites/domains and icons

After website import, including on resumed runs, the migration reconciles company website fields with their Hudu Websites records. It uses fresh Hudu data and only processes companies in the migration scope.

For a company with a blank website field, candidates must be recorded under that company's mapped ITGlue organization and match an active Website owned by the destination Hudu company. Pre-existing Hudu websites without ITGlue ownership metadata are excluded. One distinct eligible website is used directly. With several candidates, subdomains are excluded (a `www` alias counts as its root domain). If one root domain remains, it is used. With multiple root domains, a unique close match to the company name is chosen, ignoring punctuation and common legal suffixes. Name matching only ranks recorded source domains; it never invents a domain or promotes a subdomain to an unrecorded parent. Ambiguous or weak matches, and collections containing only subdomains, leave the company unchanged. Website enrichment is optional and does not add manual actions. Existing company website fields are preserved.

When a company's website field has no corresponding Hudu Website, the migration adds a website record under that company. This existence check includes archived records and websites without ITGlue mappings. Host matching ignores HTTP versus HTTPS, paths, trailing dots, and root-domain `www` aliases, so formatting differences do not create duplicates. Creation follows `ImportDomains` and `DisableWebsiteMonitoring`, including the advanced monitoring flags. Domain activity is not checked.

Decisions, source ITGlue organization/domain IDs for filled homepages, and created website IDs are saved in `CompanyWebsiteSync.json`; company mappings are updated for resume. API failures produce warnings, while unresolved choices remain in this audit log. Older website-enrichment manual actions are cleared when this phase runs. Root-domain detection uses the ICANN section of the [Public Suffix List](https://publicsuffix.org/list/), including country suffixes such as `co.uk`. The migration downloads it from the official HTTPS endpoint, with redirects disabled, and caches validated rules under `%LOCALAPPDATA%\ITGlue-Hudu-Migration`. Refreshes are attempted at most once daily. A failed or invalid download retains the last valid cache; without usable rules, optional website enrichment is skipped. The cache retains the source version and MPL 2.0 notice; no `.dat` file is bundled with the project.

Offline reconciliation checks: `pwsh -NoProfile -File tests/CompanyWebsites.Tests.ps1`.

## SSL certificates and private keys (Hudu 2.51.0+)

The `Public/Jobs/Sync-Certificates.ps1` job runs after company website reconciliation, including on resumed migrations. It follows `ImportDomains` and requires Hudu 2.51.0 or later. **`CertificatesAsAssets = $true` is the default.** Set this single option to `$false` to use the website/password route described below. In an environment or saved settings object, use `$settings.CertificatesAsAssets = $false`; for a direct job call use `-CertificatesAsAssets:$false`. Website mode also requires HuduAPI support for `TrackingMode`, `ManualSSL`, `SSLCertificate`, and `DisableUptime`.

Asset mode creates or extends a **Certificates** layout using the existing solution's shared labels: `Certificate Info` and `Notes` (RichText), `Enable HTTPS Check` (CheckBox), `Cert Issued` and `Cert Expires` (Date), and `Common Name`, `Issuer`, `Organization`, `Country`, `Subject Alternative Name`, `Serial`, `Signature Algorithm`, and `Enhanced Key Usage List` (Text). `Certificate` remains confidential (`Password`/`ConfidentialText`), intentionally differing from the other solution's Text field. `Cert Expires` tracks the validity end/NotAfter in Hudu's expiration list; `Cert Issued` is the validity start/NotBefore. Organization and country come from the certificate subject, not the mapped company or issuer. The HTTPS checkbox defaults to false; asset mode does not enable network monitoring. Certificate Info contains an HTML-escaped metadata summary, and Notes contains migration context; raw source notes are not copied.

Our additional fields remain: confidential `Password` fields for `Private Key`, `Intermediate Chain`, and `Certificate Signing Request`, plus text fields for `Host`, `Subject`, `Organizational Unit`, `Certificate Type`, `Public Key Algorithm`, `Certificate SHA256`, `ITGlue ID`, and `Source Fingerprint`. Dates and other metadata are best effort; missing or unparseable metadata stays blank and does not exclude the original certificate/key. Exported validity dates are used when local parsing cannot supply them. Successful uncapped inline imports create no websites, standalone passwords, or relations. Confidential layout fields do not appear as separate entries in a company's password list. See [Hudu asset layouts](https://support.hudu.com/hc/en-us/articles/7905521347991-Asset-Layouts) and [expiration fields](https://support.hudu.com/hc/en-us/articles/8688891380631-Expirations).

Submitted asset SAN text is capped at **1,024 characters**, and other metadata text at **8,192 characters**. Certificate, private key, intermediate chain, and CSR fields are submitted only when the complete value fits within 8,192 characters; oversized cryptographic fields are omitted, never truncated. Full certificate/chain/CSR originals are preserved together in an asset password (`AssetStorage = InlineWithArchive`); an oversized private key is saved intact in its own asset password (`InlineWithKey` when no certificate archive is needed). Material that fits stays inline. Notes point to the asset passwords. The website SSL API still receives the full original certificate. `AssetFieldLengths` records original lengths; `AssetCappedFields` retains its existing format, with zero meaning a cryptographic field was omitted. Existing complete asset values are preserved. Legacy incomplete previews are cleared only after their originals are saved and their password attachments are verified; failed attachment leaves the old fields untouched for retry. Schema upgrades fill missing public metadata while retaining populated fields and tracking preferences.

If an asset create fails, the job refreshes the company's active and archived asset inventory before attempting another POST: a 500 or timeout can occur after Hudu saves a record. A complete matching asset is reused. Otherwise it attempts a reduced asset with source identifiers, validity dates, and a pointer in Notes, and preserves the full original certificate/chain/CSR and private key in passwords attached directly to the asset. Fallback password originals are never truncated. This fallback is recorded as `AssetStorage = RelatedPasswords`, with independent archive/key/link outcomes and safe field-length diagnostics in `Certificates.json`. It does not claim the failure was caused by a length limit; generic 500 responses cannot establish that. If the post-error inventory cannot be verified, no further asset POST is attempted, but vault preservation can still proceed. Asset-mode passwords use `PasswordableType = Asset` and `PasswordableId = <asset ID>` instead of a separate relation request. The layout enables its password section. Reruns attach existing unassigned passwords with a parent-only PUT containing exactly one `asset_password` wrapper, verify the saved parent, and preserve passwords already attached elsewhere by creating a separate version. This avoids HuduAPI versions whose `Set-HuduPassword` wraps an already-wrapped detail response again. Password lookups and write responses normalize raw records, singular/plural wrappers, and wrapped arrays before checking IDs, company scope, values, or attachments. Empty/lost create responses are reconciled by name, ownership, and exact value before reporting a failure; no blind second POST is issued. Failed attachment updates remain review actions without losing the saved originals; empty responses and errors after commit are checked by rereading the password. If no asset can be verified, originals remain company passwords and can be attached on retry. Website mode continues using verified relations because direct password attachment is limited to assets.

After export resolution and company scope selection, the Certificates layout participates in preflight collisions only when at least one valid, in-scope row has certificate/key/chain/CSR material. Missing exports, out-of-scope rows, and rows without usable identities or material do not reserve this layout or require the Asset feature. Pending destination companies are included when company import is enabled. This check runs before company imports and compares existing Hudu layouts and other planned migration layouts. An existing layout with all shared labels and matching types can be extended with our missing fields; unrelated layouts and incompatible types block migration before any writes. `Password` and `ConfidentialText` are accepted as equivalent confidential types. An existing Text `Certificate` field must be made confidential before this layout can be reused. Existing custom fields and field IDs are preserved. `CertificateAssetLayout.json` records the created or adopted layout for scoped reruns. For layouts created by earlier versions of this migration, `Issued At`, `Expires At`, `Subject Alternative Names`, and `Serial Number` are renamed in place to their shared names; confidential certificate/key fields are retained unchanged. The job verifies all field types, including confidential fields and expiration tracking, before sending data. Assets are matched by company, layout, source ID, and source fingerprint; reruns reuse verified matches, changed source certificates get separate names, and unrelated/archived conflicts require review. A source fingerprint covers public certificate/chain/CSR material. Password reuse also requires exact material equality, fetching password details when list results omit the value. If the key changes while the certificate stays the same, the old password or inline key is preserved and the new key is stored as a separately named password, attached directly to the asset in asset mode or related to the website in website mode. Reruns reuse the version with the matching value. Switching modes does not delete records created by an earlier mode. Both modes contribute to the certificate/key totals, with a separate certificate-asset count.

The job reads `ssl-certificates.csv` from `ITGlueExportPath`. The supplied `CompanyMappings` (`MatchedCompanies`) list is the migration scope. It accepts a name match against a mapping's `CompanyName` or original ITGlue company name, ignoring case and extra whitespace. Names absent from this list are skipped without review actions; duplicate names elsewhere in `organizations.csv` do not block an in-scope match. If several supplied mappings match, the first with a valid Hudu company ID is used. Renamed and merged destination companies keep their mapped Hudu IDs. `SourceOrganizations` remains an optional argument for older direct calls and no longer determines scope. Old out-of-scope certificate review actions are cleared when the main migration rebuilds its report.

Every scoped certificate/key record is attempted, regardless of certificate purpose, CA status, dates, hostname coverage, or local parser support. Parsing is used only to obtain a useful address and optional metadata. In website mode the job prefers the exported host (including IP addresses and device names), then the certificate subject, a SAN, or the source name. Missing or competing website addresses use `https://<ITGlueID>.authenticationkey.invalid`. Existing manual certificates, domains, archived websites, and unrelated passwords are preserved; collisions use a separate source-ID address. The original signed certificate subject is never rewritten.

Certificates accepted by native SSL import are kept in the website record without creating an extra certificate password. Private keys are always saved separately as `ITGlue SSL <source ID> - <name> - private key`, because the website API does not accept private keys. When native SSL import fails or cannot be verified, the original certificate text, intermediate chain, and CSR are archived in `ITGlue SSL <source ID> - <name> - certificate`. Native SSL uses Hudu's first-certificate handling; chains and CSRs are not archived separately after successful native import. These passwords have portal access disabled and are related to the website. They follow `ImportDomains`, even when the separate password migration is disabled. Encrypted or unrecognized key text is retained verbatim without format/matching validation. Accidentally combined certificate/key PEMs are separated before calling the website SSL API; keys are never put in website notes. Key storage proceeds independently of certificate import. Existing archive passwords are preserved on reruns.

Native SSL import uses `TrackingMode = website` and `ManualSSL = true`; Hudu decides whether it can read the certificate. If Hudu rejects it, the job creates an archival website with SSL tracking and automatic refresh disabled, linked to the saved originals. A certificate can therefore be preserved even when Hudu cannot track its expiration. No certificate or key is generated, reissued, or modified to force acceptance. See [Hudu's manual certificate documentation](https://support.hudu.com/hc/en-us/articles/45868246075159-Tracking-Domains-and-Websites-beta-access-required).

New certificate/archival websites have uptime, DNS, WHOIS, and email checks disabled because public reachability is unknown. Manual SSL keeps expiration tracking enabled when Hudu accepts the certificate. Existing public website monitoring is retained when attaching a certificate; internal/IP, wildcard, and placeholder records have network checks disabled. Website notes record the source name/ID, derived or missing address, archive/key password IDs, and disabled tracking. Source notes are not copied. `DisableWebsiteMonitoring = true` also disables SSL and automatic refresh. Wrap-up does not re-enable checks on certificate records.

`Certificates.json` records archive, key, website and native SSL outcomes independently, plus destination IDs and retry checkpoints. It contains no certificate/key/CSR bodies, source notes, or raw API errors. Website notes likewise contain only metadata and archive references. A matching company without a valid Hudu ID, failed writes, and failed linking remain manual actions. Previously imported passwords/sites are reused; changed source material or conflicting names receive a deterministic suffix instead of overwriting existing data. Reruns can retry native SSL on an archival website while preserving its saved originals.

During live imports the job temporarily sets HuduAPI's `SkipPostRetry = true`, `SkipRetry = false`, and `ErrorMode = Throw`, restoring all three original values in `finally`. This makes read failures observable even when a direct retry inherits a silent policy from wrap-up. Retry delays and rate-limit window settings are unchanged. This allows the job to reconcile ambiguous creates before another POST. Website create/update failures trigger a complete inventory refresh before another address is tried. A unique owned match is reused; partial native saves use the same record for vault fallback. If the refresh fails or ownership is ambiguous, website writes stop while certificate/key passwords can still be saved.

For a quick test in an **initialized scoped migration session**, run the job directly. The preview makes no Hudu API requests and saves `CertificatePlan.json` without changing live checkpoints:

```powershell
$certificateJob = @{
    CsvPath = 'X:\acs-test\ssl-certificates.csv'
    MigrationLogsPath = $MigrationLogs
    CompanyMappings = @($MatchedCompanies)
    HuduVersion = $CurrentVersion
    ImportDomains = $ImportDomains
    DisableWebsiteMonitoring = $DisableWebsiteMonitoring
    CertificatesAsAssets = $CertificatesAsAssets # defaults to $true; $false uses websites/passwords
}
. .\Public\Jobs\Sync-Certificates.ps1 @certificateJob -PlanOnly
$CertificateMigrationResults | Format-Table ITGID, Name, Mode, Status, AssetID, Website, Reason -Wrap
# To import just this job with the same scope:
. .\Public\Jobs\Sync-Certificates.ps1 @certificateJob
```

The existing `Process-Certificates.ps1` remains the legacy PDF-to-article utility. Offline checks for the new job: `pwsh -NoProfile -File tests/Certificates.Tests.ps1`.

## Migration wrap-up reports

Wrap-up saves local HTML and companion CSV files in the migration logs and creates or updates these global Hudu articles:

- **Manual Actions Required Report** (`ManualActions.html` / `ManualActions.csv`).
- **ITGlue Access Restrictions Report** (`ITGlueAccessReport.html` / `ITGlueAccessReport.csv`).
- **Public ITGlue Articles Report** (`PublicITGlueArticlesReport.html` / `PublicITGlueArticlesReport.csv`), when migrated public articles are found.

Each article has its CSV attached in Related Files and links to the other reports from the current run. Article placeholders reserve the URLs before final content is published. Local reports link to each other and their CSVs, and remain available if Hudu publication or an attachment upload fails. Reruns reuse the global articles and replace earlier report CSV attachments after the new upload and article update succeed.

The manual-actions report includes legacy screenshot repair guidance when at least 20 missing-image actions have no Amazon S3 source URL. The conditional note identifies the optional repair tool and its web-access requirement. Image validation and upload failures do not count toward this threshold.

Offline report publication and CSV checks: `pwsh -NoProfile -File tests/MigrationReports.Tests.ps1`.

## ITGlue access restrictions report

Wrap-up creates or updates the global Hudu article **ITGlue Access Restrictions Report**, alongside the public articles report. It lists restricted items, their explicit user/group allowlists, source and destination links, an index of items by user/group, user roles, group members, and group organization access. This reports ITGlue resource restrictions; it does not apply permissions in Hudu or describe sign-in conditional access policies.

Access metadata is included in existing item list/show requests and retained in migration JSON and relation preloads. The only added ITGlue requests are paginated reads of `/users` and `/groups?include=users,organizations`. Their normalized results are cached in `ITGlueAccessDirectory.json` in the current run's migration logs; successful cached directories are reused on resume. The same folder contains `ITGlueAccessReport.html`, `ITGlueAccessReport.csv`, and `ITGlueAccessReport.json`, including when Hudu article publication fails. The CSV distinguishes item, user, group, and data gap rows with `RecordType`, with readable names and IDs for allowlists and memberships. Report artifacts contain item metadata and access identities, without password values, notes, or document bodies.

The report matches `group-resource-accesses` relationship pointers to the corresponding included `resource-accesses` records. Successfully migrated embedded passwords link to their parent Hudu asset, labeled **Hudu asset (password field)**. The report job can also reuse saved migration mappings and completed relation preloads outside the original session. Use `-LocalOnly` to skip Hudu article publication and `-ReportOutputPath 'C:\path\review'` to save a separate copy for review.

Coverage follows the items retrieved for the migration: passwords, flexible assets, configurations, contacts, locations, documents, and optional password folders/checklists. Missing restriction flags and unavailable allowlists are reported explicitly, including older saved runs. Document folders are not currently fetched, document allowlists may be unavailable, and inherited permissions are not calculated. Administrators have global ITGlue access even when absent from item allowlists. Group organization membership and users' `all-organizations` flags provide context rather than a complete effective-access calculation. See the [ITGlue API documentation](https://api.itglue.com/developer/) for resource-access semantics.

Flexible asset list pages retry transient ITGlue failures. A failed page stops collection before incomplete results can be cached. Embedded-password warnings identify the parent asset from its `parent-url`; the password's `resource-id` identifies the trait, not the asset. If an earlier run omitted a page, resuming its saved `AssetLayouts.json`/`Assets.json` will reuse that incomplete data. Start a fresh test from your restored Hudu snapshot to retrieve those assets again.

Embedded password fields are checked for TOTP across all assets in migration scope before Hudu layout fields are created. If any asset has `otp-enabled` or a nonempty `otp_secret` in a field, that field is omitted from the Hudu layout. Every password using that field across the layout, including passwords without TOTP, is created as a standalone Hudu password attached to its own parent asset using `passwordable_type=Asset` and `passwordable_id`. Other password fields continue to use Hudu password fields. If password metadata cannot be retrieved, the affected field is also omitted and its passwords migrate as standalone passwords. The saved source field mapping retains this routing decision for asset preparation and resume.

Passwords routed out of flexible asset fields remain part of flexible asset import: when `ImportFlexibleAssets` is enabled, they migrate even if `ImportPasswords` is disabled. That setting still controls ordinary password import. A cached fallback record without a password value or CSV row is fetched again by ID before creation; an unsuccessful detail request cannot be treated as a confirmed empty or vaulted password. Any previously merged OTP seed and enabled flag are retained.

Keep a current `passwords.csv` export for OTP seeds. The ITGlue password API tested on December 17, 2026 returned `otp-enabled: true` but omitted `otp_secret`, including with `show_password=true`. The migration preserves API seeds if supplied and otherwise uses CSV seeds. Missing or invalid seeds produce a manual action linked to the created Hudu password. Start a fresh migration from your restored Hudu snapshot to apply this routing to fields from an earlier migration; resuming saved asset results does not clear an existing password field.

## 1. Scoped Migrations - 

For scoped migrations, you can either set $ScopedMigration=2 in your environment file or elect for a scoped migration in the initialization questions. It's the final question before things kick off. 

Just before companies are migrated, you'll be able to select which ITGlue companies you'd like to include in transferring to Hudu. Only the companies you choose and assets/configurations/websites/contacts/locations belonging to those companies will transfer.

## 2. Merging ITGlue Organization Types

If you have designated an organization type (like vendor, partner, non-profit, manufacturer, client, etc), you can elect to merge one of these ITGlue organization types to a single Hudu company. If you choose this option during startup questions (or if you include $ScopeOrgTypes = 1 in your env file), you'll first select which org type will be merged into a single company in Hudu. Then you'll enter the company ID for the target company. 

Any other org types will migrate as usual, but this one org type will be centralized to one hudu company.

## 3. Checklists and checklist templates (optional, JWT)

When you opt in during the migration, checklists and checklist templates are imported using a **JWT** from ITGlue (see the **!** items at the top of this document under **What the script does migrate**). Tag-style relations to checklists from other assets are still not migrated--plan for manual cleanup where needed.

ITGlue and Hudu use similar names for different concepts, so the migration follows this model:

| Source | Scope | Reusable | Due dates / assignees | Hudu target |
| --- | --- | --- | --- | --- |
| ITGlue checklist template | Admin | Yes | No | Hudu global process template, or company process template when the template is tied to a matched ITGlue organization |
| ITGlue checklist | Company | No | Sometimes | Hudu process run on Hudu 2.41.0+ only when run-only metadata exists and the checklist's company is matched; otherwise a company/global process template with imported tasks |
| Hudu global process template | Admin | Reusable across companies | No | Closest ITGlue equivalent: checklist template |
| Hudu company process template | Company | Reusable inside one company | No | Closest ITGlue equivalent: checklist template |
| Hudu process run | Company/global/asset | No | Yes | Closest ITGlue equivalent: checklist |

Hudu process mapping:

- ITGlue checklist templates are reusable definitions, so they become Hudu process templates. With a matched company they become company process templates; otherwise they become global process templates.
- ITGlue checklists become company/global process templates first. On Hudu 2.41.0+, they are kicked off as process runs only when run-only metadata like due dates, assignees, or start/completion dates is present.


Checklist template tasks are retrieved from ITGlue's checklist template task endpoint. Checklist tasks and checklist template tasks are not interchangeable, which is why a preloaded checklist cache should be regenerated if it was created before this distinction was added.

In Chrome, you'll need the "JWT Inspector:"

<img width="206" height="276" alt="image" src="https://github.com/user-attachments/assets/fcd43f21-0c6e-47fe-a0af-d3356ebbcc6b" />
<img width="1502" height="650" alt="image" src="https://github.com/user-attachments/assets/7432610f-2899-4aa8-8b2b-33abee9596b4" />
(You might have to refresh the page to get it to show). 

Then when you click “copy token to clipboard,” that’s what you’ll need to copy into the script. 

## 4. Layout Transfers with HuduAssetLayoutTransfer.exe

You'll be prompted for a source layout to get assets from and a target/destination layout.
For the standalone script, above, a template, named mapping.ps1 will be generated. You'll also see a 'sourcefields.json' file which is for reference.

Using the labels in the 'sourcefields.json', you'll fill out the from='label' fields in mapping.ps1

Just about any source field_type can be mapped to a richtext field or a text field. Just be sure to enable HTML-stripping when targeting a text field with richtext data.

You can also add multiple source field labels to the SMOOSHLABELS array, which will combine data from said fields into a richtext field or a text field.

For filling out locationdata fields, just be sure to fill those out as if they were their own fields, even though they are themselves a singular field. 
For more information on this specific tool, please see [Switching layouts guide](./SwitchingLayouts.md)

***Layout transfer tool was made with ps2exe, which does make some false positives in AV software until code-signing is worked-in, but it is completely safe.***

## 5. Organizations with Vaulted Passwords

If you have organizations that include vaulted or AES-256-GCM encrypted passwords that require a passphrase to access (not common), you'll need to perform the migration as usual, then run the `Un-Vault-Passwords.ps1` script afterwards in the same session.

If you have many orgs with vaulted passwords, they will each need to be exported on a org-by-org basis from itglue (and can be combined.)

once you have your unvaulted password CSV(s), you can run 

```powershell
. .\Un-Vault-Passwords.ps1
```

in the same powershell session. It will prompt you for the path to your unvaulted CSV file (one csv at a time) and will decrypt and update your passwords after verifying the matches with you.


# Please Read!

We use the Magick.NET libraries that you can find [here](https://github.com/dlemstra/Magick.NET/)  Please review the licensed rights for Magick.NET here [Here](https://github.com/dlemstra/Magick.NET/blob/main/License.txt)

> ###### -These are used only when the image extension was not properly retained in the export, and so we need to determine the type and rename them. We first grab file signatures, but when those are unreliable, we fall back to trusty ImageMagick-

7Zip CLI is also bundled with this project. Please review the licensed rights for 7zip [Here](./7zip/License.txt)


---


**The original blog post may still be relevant in some cases but is mostly outdated.** See [this link instead](https://mspbook.mspgeek.org/books/hudu-scripts-in-progress/page/itglue-to-hudu-migration) or [this other link here](https://demort.hosteddocs.io/shared_article/7BKhGktLGN1FEDSVEkh1bLpF)


# Known Issues
 - Relations to SSL Certificates are not currently included

# Disclaimer

This migration tool (PowerShell scripts, packaged executable, and all other items in the repository) is provided "as-is" without any warranties or guarantees, express or implied. The authors and Hudu Technologies make no guarantees regarding the accuracy, reliability, or suitability of the script for any purpose.

By using this tool, you acknowledge that you do so at your own risk. The authors and Hudu Technologies shall not be liable for any damages, losses, or issues that may arise from its use, including but not limited to data loss, system failures, or security breaches. Always review the code thoroughly and test it in a safe environment before deploying it in a production setting.


## Community & Socials

[![Hudu Community](https://img.shields.io/badge/Community-Forum-blue?logo=discourse)](https://community.hudu.com/)
[![Reddit](https://img.shields.io/badge/Reddit-r%2Fhudu-FF4500?logo=reddit)](https://www.reddit.com/r/hudu)
[![YouTube](https://img.shields.io/badge/YouTube-Hudu-red?logo=youtube)](https://www.youtube.com/@hudu1715)
[![X (Twitter)](https://img.shields.io/badge/X-@HuduHQ-black?logo=x)](https://x.com/HuduHQ)
[![LinkedIn](https://img.shields.io/badge/LinkedIn-Hudu_Technologies-0A66C2?logo=linkedin)](https://www.linkedin.com/company/hudu-technologies/)
[![Facebook](https://img.shields.io/badge/Facebook-HuduHQ-1877F2?logo=facebook)](https://www.facebook.com/HuduHQ/)
[![Instagram](https://img.shields.io/badge/Instagram-@huduhq-E4405F?logo=instagram)](https://www.instagram.com/huduhq/)
[![Feature Requests](https://img.shields.io/badge/Feedback-Feature_Requests-brightgreen?logo=github)](https://hudu.canny.io/)



# Release Notes

## Get-MissingRelations.ps1 updated to include from-document, from locations/contacts asssets, and including both related items specifications from ITglue
This script is run at the very end but is safe to run twice, with the Matched* variables existing from the migration, it'll loop through matched Configurations and Assets (Configurations and Flexible Assets in ITGlue) and pull the latest relations

It will save variable: `$RelationsToCreate` that can be used to build relations in Hudu using the `New-HuduRelation` command. Duplicate relations won't be created as it'll throw an error so it's safe to re-run.

# Addendum / historical

Legacy and historical notes live here so the main guide can stay focused on the current migration path.

- [Manual Export Legacy](#addendum---manual-export-legacy)
- [Replace Base64 Images](#addendum---replace-base64-images)

___
- `Replace-HuduBase64Images.ps1` has been updated to use the API and will be fully adapted for fixing completed imports that placed base64 images in articles.
___
## Version 1.2
Small bug fixes
## Version 1.1
Small bug fixes
## Version 2.0.0-beta (historical)

Older documentation referred to a **2.0.0-beta** line; the current **2.x** interactive migration on `main` is the supported path. The notes below still apply to companion utilities.

## Version 2.x - Well tested but still beta version (historical)
Older versions saved settings under `%APPDATA%\HuduMigration`. Current Full initialization always creates a fresh debug folder; those older profiles are read only when explicitly selected with `-SettingsFile`.

Settings that will be saved include API Keys, URLs, Prefixes, and so on. You can modify the settings.json file directly as long as you use values that are expected. 

**Settings that are not saved include the migration preferences (such as what entities to migrate)**

*TIP: Dot-source the main script from the repo root, for example `. .\ITGlue-Hudu-Migration.ps1`, so the session keeps answers in context and you can re-run as necessary.*

- Powershell Secure Strings are used in Settings to encrypt sensitive API Keys
- Full initialization now creates a fresh run; Lite helper initialization reuses an existing run.
- Keep each run's debug folder, including `settings`, `logs`, and `errors`.
- URL Rewrites have been updated to apply to all Rich Text asset fields, articles, Company Quick Notes, and Password notes
- Image Upload has been improved to use the Hudu API endpoint instead of Base64 and will include the best quality image available
- `Add-HuduAttachmentsViaAPI.ps1` uploads attachments through the Hudu API and checks existing uploads by destination type, asset ID, and exported filename. If existing uploads cannot be loaded, duplicate checks apply only within the current run.
- Previously unsupported tagged relations have been supplemented by doing regular related items instead of tags (Articles, AssetPasswords)
- Archived Assets will be archived even after migration
- URL rewriting uses your ITGlue tenant URL and standard ITGlue links; retired custom-domain settings are ignored.

### Addendum - Flags / FlagTypes (labels are preferred)
If you choose to migrate flags during setup, that path expects **Hudu `2.40.0` or later** (the script will prompt accordingly).

### Addendum - Replace Base64 Images
Use this script to replace previous migrations that embedded Base64 images into your articles. If your Hudu is crashing or running out of memory trying to retrieve articles, this will generally fix it. If API isn't sufficient for collecting the articles you can switch to direct database access with an older version of this script.


### Addendum - Manual Export Legacy

The manual export flow is the historical way to prepare migration data. It is still useful if API export is unavailable, disabled, or being handled separately.

1. Log into ITGlue as a Super Admin and go to Admin > Export. You can choose to run an export with or without activity logs. Activity logs are not needed for the migration and can make the export take longer. ITGlue will email you when the export is completed, normally within 30 minutes.
<img width="750"  alt="IT_Glue_Migration_Guide" src="https://github.com/user-attachments/assets/e5b2c49d-6ae5-4960-844e-5f28390de665" />

**Important:** If presented with a checkbox asking whether or not to include passwords, be sure to do so.

<img width="750" alt="include-passwords" src="https://github.com/user-attachments/assets/e75f9966-8eee-4696-b683-e8acbf150b17" />

2. Once the export is complete, navigate back to Admin > Export in ITGlue, download the ZIP file, and save it to a safe place. We generally recommend somewhere easy like `C:\temp\export`. ***Do not unzip the files yet.***

3. Extract the ZIP with 7-Zip into the folder configured as `ITGlueExportPath`. ITGlue exports can include filenames that Windows Explorer does not handle correctly, which can cause article files to extract with strange characters or fail to migrate cleanly.

Do not manipulate or rename the extracted files after extraction.
