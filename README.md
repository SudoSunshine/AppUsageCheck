# AppUsageCheck
BETA - Shows per-computer app foreground minutes from Jamf Pro, ranked to find rarely used apps.

Review before use.

Shows how many minutes an app was in front on each Mac, so you can find where it is rarely used. Minutes are per computer, not per person.

Requirements

macOS with Command Line Tools (xmllint, python3)
Jamf Pro with app usage collection turned on
A Jamf Pro API client or account that can read computers, groups, inventory, and app usage
Usage

bash app_usage_check.sh
Answer the prompts. Results are saved in a new folder you choose.

Security

Run it from an admin workstation. Do not deploy it as a Jamf policy script.
Keep secrets out of shell history. Use a keychain or a secrets manager.
Not yet tested

Large groups, token expiry during a long run, and inventories with more than one page.

License

MIT. See LICENSE.
