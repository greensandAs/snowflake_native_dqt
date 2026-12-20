# DQ Framework — Native App package

Packages the DQ Framework as a Snowflake Native App. The repo (`ddl_dml/`, `procedures/`, `app/`) stays
the place where you develop and deploy with schemachange / `utility/deploy.py`. This folder only builds
the app from those sources.

| Object | Name |
|---|---|
| Application package | `DQ_NATIVE_APP_PKG` (distribution `INTERNAL`) |
| Test application | `DQ_NATIVE_APP` (debug mode) |

## Layout

```
dq_native_app/
├── snowflake.yml          # Snowflake CLI project (package + test app)
├── build.py               # repo → app/scripts and app/streamlit
└── app/
    ├── manifest.yml       # hand-written
    ├── setup_script.sql   # hand-written
    ├── README.md          # hand-written, shown to consumers
    ├── scripts/           # GENERATED: framework.sql
    └── streamlit/         # GENERATED: copy of app/
```

Never edit `app/scripts/` or `app/streamlit/` by hand. Change the repo, then rebuild.

## Build and test

```bash
python dq_native_app/build.py
cd dq_native_app
snow app run --role DWHBI_DEVELOPER --warehouse DWHBI_DEVELOPER_WH   # creates or upgrades DQ_NATIVE_APP
```

In a Snowsight Workspace, `snow app run` fails cleaning `output/deploy` on the stage mount
("Directory not empty"). Run it from a copy on local disk instead:

```bash
rm -rf /tmp/dqna && mkdir /tmp/dqna && cp -r dq_native_app/snowflake.yml dq_native_app/app /tmp/dqna/
cd /tmp/dqna && snow app run --role DWHBI_DEVELOPER --warehouse DWHBI_DEVELOPER_WH
```

Then follow the grant steps in `app/README.md` for the test app (database role on a source database,
warehouse usage, optional `USAGE_VIEWER`).

## What build.py changes in the packaged copy

| Repo | App |
|---|---|
| `USE DATABASE` / `USE SCHEMA` | Removed (not allowed in a setup script); every object is qualified with `METADATA.` |
| `{{framework_db}}`, `DQ_FRAMEWORK.METADATA.` | `METADATA.` inside the app; `DQ_JOB_EXEC_CONFIG` is set to the app name at install |
| `EXECUTE AS CALLER` | `EXECUTE AS OWNER` (Native Apps have no unrestricted caller's rights, and restricted caller's rights can't write to the app's own tables) |
| `GRANT … TO ROLE` (V1.4) | Dropped |
| Retention task (V1.2) | Dropped; it needs a consumer warehouse. `SP_DATA_RETENTION_CLEANUP` is still installed |
| Cost views (V1.6) | Moved into `METADATA.SP_ENABLE_COST_VIEWS()`, which skips views until `USAGE_VIEWER` is granted |
| `app/shared/db.py` | Framework database = `CURRENT_DATABASE()` |
| `app/pages/home.py` | Cost-dashboard link removed (Snowsight dashboards can't be packaged) |
| `pyproject.toml`, `uv.lock`, `snowflake.yml` | Not copied; the app uses the warehouse runtime and `environment.yml` |

`build.py` stops with an error if a patch no longer matches or a hard-coded `DQ_FRAMEWORK` reference
remains, so repo changes that break the package show up at build time.

## Release

```bash
cd /tmp/dqna            # or dq_native_app on a local machine
snow app version create V1_0 --role DWHBI_DEVELOPER
snow sql -q "ALTER APPLICATION PACKAGE DQ_NATIVE_APP_PKG SET DEFAULT RELEASE DIRECTIVE VERSION = V1_0 PATCH = 0"
```

To share outside your organization, set `distribution: external` in `snowflake.yml`. That triggers the
Snowflake security scan, which must pass before you can create a listing.

## Known limits

- Scheduled DQ runs need the `EXECUTE TASK` privilege approved by an ACCOUNTADMIN. Not tested yet.
- The app has no USD/INR cost (no `ORGANIZATION_USAGE` access); cost views report credits.
- Seed tables (`DQ_EXPECTATION_*`) are reloaded on every upgrade, like the repo's V1.1 script.
- Procedures live in the non-versioned `METADATA` schema (same as the repo) and are replaced on upgrade.
- Referential integrity rules read a second (parent) table: the consumer must grant the app SELECT on it, the same way as on the dataset itself (database role granted to the application).
- The Streamlit UI hasn't been tested inside the app yet; open `DQ_NATIVE_APP` in Snowsight to check it.
