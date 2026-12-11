#!/usr/bin/env bash

# cPanel accounts: the UAPI over HTTPS (port 2083, an API token per account) for the domains, and
# SSH for everything that touches the site (the database dump, the files, the deploy, the log). The
# hooks the hosting dispatcher (fun-cpanel-tool.sh) calls for one project directory. Everything
# defaults to read-only; --link, --push, --pull-db and --pull-files each demand their flag.

# The dashboard passes the tokens map as CPANEL_API_TOKENS (JSON, keyed user@host), the hosts whose
# certificate goes unchecked as CPANEL_SELF_SIGNED_HOSTS (JSON list) and the key as CPANEL_SSH_KEY; on
# the host they come from core/config/plugin.cpanel.settings.yml.
#
# A token is bound to its server: only a key `user@host` is read, for that user at that host. The link
# file sits in the project, and a repository may ship one, so the link chooses which bound token to use,
# never where a token goes. A bare `user` key (the form before 1.0.15) is never sent anywhere.
function cpanel_settings_json() {
  if [ -n "${CPANEL_API_TOKENS:-}" ] ; then
    printf '{"api_tokens":%s,"self_signed_hosts":%s}' "${CPANEL_API_TOKENS}" "${CPANEL_SELF_SIGNED_HOSTS:-[]}" ;
    return 0 ;
  fi
  # Either `key: {a: b}` / `key: [a, b]` on one line, or a nested map / list under `key:`.
  python3 - "${WORKSPACE_CONFIG}/plugin.cpanel.settings.yml" <<'PY' 2>/dev/null
import re,sys,io,json
s=io.open(sys.argv[1],encoding='utf-8').read()
def q(v): return v.strip().strip('"\'')
def block(key):
    m=re.search(r'^'+key+r':[ \t]*([\{\[].*[\}\]])[ \t]*$', s, re.M)
    if m:
        inner=m.group(1)[1:-1]
        if m.group(1).startswith('['): return [q(x) for x in inner.split(',') if q(x)]
        out={}
        for pair in inner.split(','):
            if ':' in pair:
                k,v=pair.split(':',1); out[q(k)]=q(v)
        return out
    out=None; on=False
    for line in s.split('\n'):
        if re.match(r'^'+key+r':\s*$', line): on=True; continue
        if on:
            if line and not line.startswith(' '): break
            mm=re.match(r'^\s+-\s*(.*?)\s*$', line)
            if mm:
                out=out if isinstance(out,list) else []; out.append(q(mm.group(1))); continue
            mm=re.match(r'^\s+([^#\s:]+):\s*(.*?)\s*$', line)
            if mm:
                out=out if isinstance(out,dict) else {}; out[q(mm.group(1))]=q(mm.group(2))
    return out
print(json.dumps({"api_tokens": block('api_tokens') or {}, "self_signed_hosts": block('self_signed_hosts') or []}))
PY
}

# The token bound to user@host on stdout, or nothing; why there is none goes to stderr.
function cpanel_token_for() {
  local user="$1" host="$2";
  cpanel_settings_json | python3 -c 'import json,sys
d=json.load(sys.stdin); m=d.get("api_tokens") or {}
user=sys.argv[1]; host=sys.argv[2].strip().lower().rstrip(".")
ok=lambda v: str(v or "").strip() not in ("", "CHANGE_ME")
conf="under api_tokens in core/config/plugin.cpanel.settings.yml"
for k,v in m.items():
    if "@" in k:
        u,h=k.rsplit("@",1)
        if u==user and h.strip().lower().rstrip(".")==host:
            if ok(v): print(v); sys.exit(0)
            break
if ok(m.get(user)):
    sys.exit("The token of %s is not bound to a server: rename its key to %s@<its cPanel server> %s. Nothing was sent to %s, the host this link names." % (user,user,conf,host))
for k,v in m.items():
    if k.startswith(user+"@") and ok(v):
        sys.exit("The token of %s is bound to %s, not to %s, the host this link names: nothing was sent." % (user,k.rsplit("@",1)[1],host))
sys.exit("No API token for %s@%s: add %s@%s: <token> %s (cPanel → Security → Manage API Tokens)." % (user,host,user,host,conf))' "${user}" "${host}" ;
}

# Whether the settings let this host's certificate go unchecked (a server with a self-signed one).
function cpanel_self_signed() {
  cpanel_settings_json | python3 -c 'import json,sys
h=sys.argv[1].strip().lower().rstrip(".")
sys.exit(0 if any(str(x).strip().lower().rstrip(".")==h for x in (json.load(sys.stdin).get("self_signed_hosts") or [])) else 1)' "$1" 2>/dev/null ;
}

function cpanel_ssh_key() {
  local k="${CPANEL_SSH_KEY:-${ssh_key:-~/.ssh/id_ed25519}}";
  printf '%s' "${k/#\~/${HOME}}";
}

# The account's API token is what the UAPI calls need (the domains: the status, --environments,
# --select); SSH (the pulls, the deploy, the log) does not. An empty value or CHANGE_ME is no token.
function ensure_cpanel_token() {
  local user host;
  user="$(cpanel_link_get "$1" user)"; host="$(cpanel_link_get "$1" host)";
  cpanel_token_for "${user}" "${host}" 2>&1 >/dev/null ;
  [ -n "$(cpanel_token_for "${user}" "${host}" 2>/dev/null)" ] ;
}

function ensure_cpanel() {
  for tool in ssh rsync curl python3 ; do
    command -v "${tool}" > /dev/null 2>&1 || { echo "${tool} is not installed, and the cPanel tool needs it."; return 1; } ;
  done
  # --environments and --select read the account's domains through the UAPI: without the token they
  # can only fail, and --select would blame the domain it was given.
  if [ "${ENVIRONMENTS:-no}" == 'yes' ] || [ ! "${SELECT:-_none_}" == '_none_' ] ; then
    ensure_cpanel_token "${WORKSPACE_ROOT}/${doc_name}/${PROJECT_NAME}" || return 1 ;
  fi
  return 0 ;
}

# The link is user@host:/remote/docroot, kept as three keys; the id the dashboard shows is user@host.
function cpanel_do_link() {
  local project_path="$1" spec="$2" user host remote;
  [[ "${spec}" =~ ^([^@]+)@([^:]+):(/.+)$ ]] || { echo "A cPanel link is user@host:/remote/docroot, got: ${spec}"; return 1; } ;
  user="${BASH_REMATCH[1]}"; host="${BASH_REMATCH[2]}"; remote="${BASH_REMATCH[3]}";
  cpanel_link_set "${project_path}" id "${user}@${host}" ;
  cpanel_link_set "${project_path}" user "${user}" ;
  cpanel_link_set "${project_path}" host "${host}" ;
  cpanel_link_set "${project_path}" remote "${remote}" ;
  if ssh -i "$(cpanel_ssh_key)" -o BatchMode=yes -o ConnectTimeout=10 "${user}@${host}" "test -d '${remote}'" 2>/dev/null ; then
    echo "  SSH reaches ${user}@${host} and ${remote} exists." ;
  else
    echo "  SSH could not reach ${user}@${host} with $(cpanel_ssh_key) (or ${remote} is missing): authorize the key in cPanel → Security → SSH Access." ;
  fi
}

function cpanel_uapi() {
  local project_path="$1" call="$2" user host token;
  ensure_cpanel_token "${project_path}" >&2 || return 1 ;
  user="$(cpanel_link_get "${project_path}" user)"; host="$(cpanel_link_get "${project_path}" host)";
  token="$(cpanel_token_for "${user}" "${host}" 2>/dev/null)";
  [[ "${host}" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "The link names no valid host: ${host}" >&2; return 1; } ;
  # The header from a file only this user can read, never on curl's command line (ps, /proc/<pid>/cmdline);
  # the certificate checked unless the settings list the host in self_signed_hosts.
  local dir tls=() rc;
  cpanel_self_signed "${host}" && tls=(-k) ;
  dir="$(mktemp -d)" || return 1 ;
  ( umask 077; printf 'Authorization: cpanel %s:%s\n' "${user}" "${token}" > "${dir}/headers" ) ;
  curl -sS "${tls[@]}" -m 30 -H "@${dir}/headers" "https://${host}:2083/execute/${call}" ; rc=$? ;
  rm -rf "${dir}" ;
  return ${rc} ;
}

function cpanel_list_environments() {
  cpanel_uapi "$1" DomainInfo/list_domains | python3 -c 'import json,sys
d=json.load(sys.stdin).get("data",{})
for x in [d.get("main_domain")]+d.get("addon_domains",[])+d.get("sub_domains",[]):
    if x: print(x)' 2>/dev/null ;
}

function cpanel_do_environments() {
  local project_path="$1";
  cpanel_uapi "${project_path}" DomainInfo/list_domains | python3 -c 'import json,sys
d=json.load(sys.stdin).get("data",{})
print("  %-40s %s" % (d.get("main_domain",""), "main   https://"+d.get("main_domain","")))
for x in d.get("addon_domains",[]): print("  %-40s %s" % (x, "addon  https://"+x))
for x in d.get("sub_domains",[]): print("  %-40s %s" % (x, "sub    https://"+x))
for x in d.get("parked_domains",[]): print("  %-40s %s" % (x, "alias"))' 2>/dev/null \
    || { echo "  (could not list the domains — check the API token and that https://$(cpanel_link_get "${project_path}" host):2083 answers)"; return 1; } ;
  cpanel_uapi "${project_path}" Quota/get_quota_info 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin).get("data",{})
print("  disk: %s MB of %s MB" % (d.get("megabytes_used","?"), d.get("megabyte_limit","?")))' 2>/dev/null ;
}

function cpanel_ssh() {
  local project_path="$1"; shift;
  ssh -i "$(cpanel_ssh_key)" -o BatchMode=yes -o ConnectTimeout=15 "$(cpanel_link_get "${project_path}" id)" "$@" ;
}

function cpanel_pull_db() {
  local project_path="$1" acct="$2" env="$3" stamp out dump safety remote;
  remote="$(cpanel_link_get "${project_path}" remote)";
  stamp="$(date +%Y-%m-%d-%H%M%S)";
  out="${backups}/${doc_name}/${PROJECT_NAME}";
  mkdir -p "${out}" ;
  dump="${out}/${PROJECT_NAME}-cpanel-${env}-${stamp}.sql.gz";
  safety="${out}/${PROJECT_NAME}-before-cpanel-pull-${stamp}.sql.gz";
  echo "";
  echo "Pulling the database of ${env} on ${acct} (drush sql:dump in ${remote}).";
  echo "  This is client data: it lands on this machine and in ${out}.";
  echo "";
  cpanel_safety_export "${project_path}" "${safety}" ;
  echo "Dumping over SSH.";
  cpanel_ssh "${project_path}" "cd '${remote}' && (command -v drush >/dev/null 2>&1 && drush sql:dump --gzip || ../vendor/bin/drush sql:dump --gzip)" > "${dump}" || return 1 ;
  [ -s "${dump}" ] || { echo "The dump is empty — is drush on the server (vendor/bin/drush beside the docroot)?"; return 1; } ;
  cpanel_import_dump "${project_path}" "${dump}" || return 1 ;
  echo "";
  echo "  Imported ${env} into ${doc_name}/${PROJECT_NAME}.";
  echo "    pulled dump:   ${dump}";
  echo "    local backup:  ${safety}";
}

function cpanel_pull_files() {
  local project_path="$1" acct="$2" env="$3" docroot remote;
  remote="$(cpanel_link_get "${project_path}" remote)";
  docroot="$(cpanel_docroot "${project_path}")";
  [ -z "${docroot}" ] && { echo "No web/ or docroot/ in ${doc_name}/${PROJECT_NAME} — nothing to pull files into."; return 1; } ;
  echo "";
  echo "rsync ${acct}:${remote}/sites/default/files → ${docroot}/sites/default/files (adds and overwrites, never deletes).";
  mkdir -p "${project_path}/${docroot}/sites/default/files" ;
  rsync -az --info=progress2 -e "ssh -i $(cpanel_ssh_key) -o BatchMode=yes" "${acct}:${remote}/sites/default/files/" "${project_path}/${docroot}/sites/default/files/" || return 1 ;
  echo "  If Drupal still shows broken images: ddev drush cr";
}

function cpanel_do_push() {
  local project_path="$1" acct="$2" env="$3" docroot remote a;
  remote="$(cpanel_link_get "${project_path}" remote)";
  docroot="$(cpanel_docroot "${project_path}")";
  [ -z "${docroot}" ] && { echo "No web/ or docroot/ in ${doc_name}/${PROJECT_NAME} — nothing to deploy."; return 1; } ;
  echo "Deploy ${docroot}/ of ${doc_name}/${PROJECT_NAME} → ${acct}:${remote}/ (${env})";
  echo "  rsync --delete, excluding sites/default/files, sites/*/settings*.php, .git, .ddev. The live site changes.";
  read -r -p "  Continue? [y/N] " a < /dev/tty || return 1 ;
  [[ "${a}" =~ ^[Yy] ]] || { echo "Not deployed."; return 1; } ;
  rsync -az --delete --info=progress2 -e "ssh -i $(cpanel_ssh_key) -o BatchMode=yes" \
    --exclude 'sites/default/files' --exclude 'sites/*/settings*.php' --exclude '.git' --exclude '.ddev' \
    "${project_path}/${docroot}/" "${acct}:${remote}/" || return 1 ;
  if [ -d "${project_path}/vendor" ] ; then
    echo "  vendor/ is beside the docroot locally: syncing it to $(dirname "${remote}")/vendor/ too.";
    rsync -az --delete -e "ssh -i $(cpanel_ssh_key) -o BatchMode=yes" "${project_path}/vendor/" "${acct}:$(dirname "${remote}")/vendor/" || return 1 ;
  fi
  echo "  Deployed. Clear caches on the server: ssh ${acct} 'cd ${remote} && drush cr'";
}

function cpanel_do_logs() {
  local project_path="$1" remote;
  remote="$(cpanel_link_get "${project_path}" remote)";
  cpanel_ssh "${project_path}" "for f in '${remote}/error_log' \"\$HOME/logs/\"*error_log; do [ -f \"\$f\" ] && { echo \"— \$f —\"; tail -50 \"\$f\"; }; done" ;
}

function cpanel_status() {
  local project_path="$1" acct="$2" missing rc=0;
  if [ -z "${acct}" ] ; then
    echo "    (the link is user@host:/remote/docroot)";
    return 0 ;
  fi
  echo "    remote:  $(cpanel_link_get "${project_path}" remote)";
  echo "";
  # The domains come from the UAPI: without the tools or the account's API token, say once what is
  # missing and fail. The link, the remote and the console are known here and still show.
  if missing="$(ensure_cpanel && ensure_cpanel_token "${project_path}")" ; then
    cpanel_do_environments "${project_path}" || rc=1 ;
  else
    [ -n "${missing}" ] && sed 's/^/  /' <<< "${missing}" ;
    rc=1 ;
  fi
  echo "";
  echo "  Console: https://$(cpanel_link_get "${project_path}" host):2083/";
  echo "  Data: --pull-db and --pull-files bring the site down into DDEV over SSH; --push deploys with rsync.";
  return ${rc} ;
}
