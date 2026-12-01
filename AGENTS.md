# Repository guidelines

This repository is a small public Cursor / Grok Build plugin. Keep changes
minimal and scoped to the plugin surface (manifest, skill, mount scripts, docs,
CI).

## Secrets

Never commit secrets, tokens, credentials, or personal data. Do not hardcode
account IDs, vault IDs, item IDs, bucket names, or sample keys. Configuration
belongs in environment variables or 1Password, documented only by variable name.

## Shell scripts

Every `*.sh` file must pass:

```bash
bash -n path/to/script.sh
shellcheck path/to/script.sh
```

Prefer `set -u`, quote expansions, English comments and messages, and explicit
exit codes. Do not pass credentials on argv or write them to disk.
