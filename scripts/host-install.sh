#!/usr/bin/env bash
## The host side of the cPanel plugin: the CLI on this machine and the dashboard's credentials.
## Run by core/scripts/plugins.sh --install cpanel, and by core/scripts/install.sh for every installed
## plugin that ships one. Idempotent: whatever is already there is reported, not redone. Offered,
## never automatic: a hosting CLI carries cloud credentials for real environments.
set -u
WORKSPACE_ROOT="${WORKSPACE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../.." && pwd)}";

# A token counts once it is keyed user@host and is not CHANGE_ME, on one line ({…}) or nested under api_tokens:.
STATE="$(awk '/^api_tokens:/{on=1; sub(/^api_tokens:[ \t]*/,""); if ($0!="") print; next} on&&/^[^ #]/{on=0} on&&!/^[ \t]*#/{print}' "${WORKSPACE_ROOT}/core/config/plugin.cpanel.settings.yml" 2>/dev/null | grep -oE '[A-Za-z0-9_.-]+@[A-Za-z0-9.-]+:[[:space:]]*[^ ,}]+' | grep -v 'CHANGE_ME' | head -1)";
case "${STATE}" in
  '') printf '  ✗ %-16s %s\n' "api_tokens" "no token keyed user@host in plugin.cpanel.settings.yml — the dashboard cannot reach cPanel" ;;
  *)                       printf '  ✓ %-16s %s\n' "api_tokens" "set (plugin.cpanel.settings.yml)" ;;
esac

