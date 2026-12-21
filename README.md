# App Usage Check.sh

![Status](https://img.shields.io/badge/status-BETA-orange.svg)
![Version](https://img.shields.io/badge/version-1.0.29-green.svg)
![License](https://img.shields.io/badge/license-MIT-blue.svg)
![Shell](https://img.shields.io/badge/shell-bash-yellow.svg)
![macOS](https://img.shields.io/badge/macOS-13.0+-blue.svg)
![Jamf Pro](https://img.shields.io/badge/Jamf%20Pro-10.32+-orange.svg)

> **BETA:** This script is under active development. Test it on a non-production Mac before relying on it.

Tested against one Jamf Pro instance with three computers. Review it before you use it on your own data.

Shows how many minutes an app was in front on each Mac, so you can find where it is rarely used. Minutes are per computer, not per person.

## Requirements

- macOS with Command Line Tools (`xmllint`, `python3`; run `xcode-select --install` if they are missing)
- Jamf Pro with app usage collection turned on
- A Jamf Pro API client or account that can read computers, groups, inventory, and app usage

## Usage

```bash
bash app_usage_check.sh
```

Answer the prompts. Results are saved in a new folder you choose, by default on the signed-in user's Desktop.

The script runs from Terminal, from a code runner, or as root with `sudo`. When it runs as root, the results folder is handed back to the signed-in user.

To skip the prompts, set any of these environment variables first:

| Variable | Values | Default |
|----------|--------|---------|
| `JAMF_URL` | Host name only, for example `yourinstance.jamfcloud.com` | asked |
| `JAMF_AUTH` | `client` or `basic` | asked |
| `JAMF_CLIENT_ID`, `JAMF_CLIENT_SECRET` | API client | asked (secret hidden) |
| `JAMF_USERNAME`, `JAMF_PASSWORD` | Basic auth (use one method only) | asked (password hidden) |
| `TARGET_MODE` | `one`, `many`, `group` | asked |
| `ID_TYPE` | `name`, `id` | asked |
| `TARGETS` | Comma-separated names or IDs | asked |
| `APP_FILTER` | App name, for example `Safari.app` (empty = all apps) | asked |
| `DAYS_BACK` | 1 to 366 | asked (default 30) |
| `OUTPUT_DIR` | Folder to save results in | folder picker |
| `STALE_DAYS` | 1 to 366: a check-in older than this is STALE | 14 |
| `RETRY_COUNT` | 0 to 10: retries for a failed Jamf request | 3 |
| `RETRY_DELAY` | 0 to 60 seconds before the first retry (doubles each time) | 2 |
| `INV_PAGE_SIZE` | 1 to 2000 inventory records per request | 2000 |
| `LARGE_GROUP_THRESHOLD` | Show the "can take a long time" note above this many computers | 50 |

## How it works

1. **Sign in.** The script gets a token with the method you chose and checks it. The token is revoked when the run ends. Secrets and tokens go into private curl config files, never onto the command line.
2. **Check the server.** It stops if app usage collection is off, because every computer would then show no data.
3. **Resolve the targets.** Names or IDs are looked up one at a time. A group is expanded to its members.
4. **Load the inventory.** Serial numbers and last check-in times come from Jamf inventory, read in pages. If a target is missing from the saved copy, the inventory is reloaded.
5. **Fetch usage per computer.** Each computer's usage for the date range is saved as raw XML. Failed requests are retried with a delay that doubles each time, then one more pass covers the computers that still failed.
6. **Build the reports.** The XML is converted to rows. Rows for one app on one day are added together. Text that starts with `=`, `+`, `@`, `-`, or a tab is prefixed with `'` in the CSV, so a spreadsheet will not run it as a formula.
7. **Rank and summarise.** For an app filter, computers are listed in this order: recent check-in with data, then STALE or unknown with data, then no data, then failed. Within each group, least foreground time comes first. A computer with 0 minutes was not in front during the range; it is not proof the app is unused.

## Output

Each run makes a folder named `app_usage_YYYYMMDD_HHMMSS`:

- `app_usage_report.csv`: one row per computer, app and day (`_2`, `_3`, ... for later checks). A computer with no data or a failed request gets one row with a blank date and minutes, and `(no usage data)` or `(request failed)` in the app column.
- `app_usage_summary.csv`: one row per computer for the app filter, including no-data and failed computers
- `usage_rows.tsv`: the data the summaries are built from
- `usage_raw/`: the raw XML from Jamf for each computer

`last_check_in` and "Checked in" are dates in the Mac's own time zone. Jamf reports times in UTC, and the script converts them.

A computer is in one of three usage states. **ok**: data returned, and 0 minutes means the app was not in front. **no data**: Jamf returned nothing for the range; this is not 0. **failed**: the request failed; this is not 0.

If Jamf reports the same app more than once on the same day, the script adds the minutes together and prints a warning. Check that computer in Jamf Pro to confirm the entries are real.

## Security

- Run it from an admin workstation. Do not deploy it as a Jamf policy script.
- Keep secrets out of shell history. Use a keychain or a secrets manager. A typed `JAMF_PASSWORD=...` stays in history.
- Credentials and tokens are passed to `curl` through files readable only by you, never on the command line.
- The token is revoked when the run ends.
- Only `https://` is used, and redirects are not followed.
- Results contain serial numbers, computer names and app usage. Keep them private.

## Tests

Unit tests (these do not contact Jamf Pro):

```bash
bash tests/test_app_usage_check.sh
```

They cover the helper functions.

### Past test results

| Date | Test | Result |
|------|------|--------|
| 2026-12-18 | Unit tests (32 cases), `shellcheck` on script and tests | All pass, no warnings |
| 2026-12-18 | Fake Jamf server, three scenarios (all apps, app filter, two checks in one run) | CSV output identical before and after the final cleanup pass |
| 2026-12-18 | Live run: one group of three Macs, 30 days, all apps | 115 rows. Every app-day total matched the raw XML (2,794 minutes). One computer with no data shown as blank, not 0. One duplicate app entry was warned about and added together |

## Not yet tested

Large groups, token expiry during a long run, inventories with more than one page, running as root (with `sudo` or from an app), and a computer that is never in Jamf inventory (the inventory is reloaded on every check for it).

## License

MIT. See [LICENSE](LICENSE).
