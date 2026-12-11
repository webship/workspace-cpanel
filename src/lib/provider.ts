/**
 * cPanel, as a hosting provider.
 *
 * The link is `.cpanel/workspace.yml` (user, host, remote docroot); the account's domains come from
 * the UAPI over HTTPS with the account's API token from plugin.cpanel.settings.yml; the pulls, the
 * deploy and the log go over SSH through cmd-tools-cpanel.sh in a screen session.
 *
 * A token is bound to its server in the settings (`api_tokens` keyed `user@host`) and is sent only
 * there: the link file sits in the project, and a repository may ship one, so the link chooses which
 * bound token to use, never where a token goes. The certificate is checked unless the settings list
 * the host in `self_signed_hosts`, and the header is read from a file only this user can read.
 */

/** A host as the settings and a link write it: lower case, no trailing dot. */
export const normHost = (h: unknown): string => String(h == null ? '' : h).trim().toLowerCase().replace(/\.$/, '');

/**
 * The token for `user` at `host`, or why there is none. Only a key `user@host` binds a token to a
 * server; a bare `user` key (the form before 1.0.15) is never sent anywhere and says what to rename.
 */
export function boundToken(map: unknown, user: string, host: string): { token: string } | { why: string } {
  const m = map && typeof map === 'object' ? (map as Record<string, unknown>) : {};
  const want = `${user}@${normHost(host)}`;
  for (const [k, v] of Object.entries(m)) {
    const at = k.lastIndexOf('@');
    if (at < 1) continue;
    if (`${k.slice(0, at)}@${normHost(k.slice(at + 1))}` === want) {
      const t = configured(v);
      return t ? { token: t } : { why: `no token for ${want}` };
    }
  }
  if (configured(m[user])) return { why: `the token of ${user} is not bound to a server: rename its key to ${user}@<its cPanel server> in api_tokens; nothing was sent to ${normHost(host)}` };
  const other = Object.keys(m).find((k) => k.startsWith(`${user}@`) && configured(m[k]));
  if (other) return { why: `the token of ${user} is bound to ${normHost(other.slice(other.lastIndexOf('@') + 1))}, not to ${normHost(host)}: the link is refused` };
  return { why: `no token for ${want}` };
}

/** Whether the settings let this host's certificate go unchecked (a server with a self-signed one). */
export function selfSigned(list: unknown, host: string): boolean {
  return Array.isArray(list) && list.some((h) => normHost(h) === normHost(host));
}

/** Run `fn` with curl arguments that read these headers from a 600 file, removed after: never on curl's command line. */
export async function withHeaderFile<T>(headers: string[], fn: (args: string[]) => Promise<T>): Promise<T> {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ws-cpanel-'));
  const file = path.join(dir, 'headers');
  fs.writeFileSync(file, `${headers.join('\n')}\n`, { mode: 0o600 });
  try { return await fn(['-H', `@${file}`]); } finally { fs.rmSync(dir, { recursive: true, force: true }); }
}

import fs from 'fs';
import os from 'os';
import path from 'path';
import type { PluginApi, PluginLib } from '@webship.co/workspace-plugin-api';
import { configured } from '@webship.co/workspace-hosting';
import type { EnvInfo, EnvRow, HostingLink, HostingProvider } from '@webship.co/workspace-hosting';

import { cpanelLinkOf } from './link';

export function cpanelProvider(api: PluginApi): HostingProvider {
  const settings = () => api.settings.read() || {};


  const jobEnv = (): NodeJS.ProcessEnv | null => {
    const map = settings().api_tokens;
    const any = map && typeof map === 'object' && Object.values(map as Record<string, unknown>).some((v) => configured(v));
    const self = Array.isArray(settings().self_signed_hosts) ? settings().self_signed_hosts : [];
    return any ? { ...process.env, CPANEL_API_TOKENS: JSON.stringify(map), CPANEL_SELF_SIGNED_HOSTS: JSON.stringify(self), CPANEL_SSH_KEY: String(settings().ssh_key || '~/.ssh/id_ed25519') } : null;
  };

  async function environments(link: HostingLink, lib: PluginLib, env: NodeJS.ProcessEnv): Promise<EnvInfo> {
    const fields = (link as any).fields || {};
    const user = String(fields.user || ''); const host = normHost(fields.host);
    const id = link.id as string;
    if (!user || !/^[a-z0-9.-]+$/.test(host)) return { id, rows: [], why: 'the link names no user or no valid host' };
    const found = boundToken(settings().api_tokens, user, host);
    if (!('token' in found)) return { id, rows: [], why: found.why };
    const tls = selfSigned(settings().self_signed_hosts, host) ? ['-k'] : [];
    const out = await withHeaderFile([`Authorization: cpanel ${user}:${found.token}`], (auth) => lib.run('curl',
      ['-sS', ...tls, '-m', '30', ...auth, `https://${host}:2083/execute/DomainInfo/list_domains`],
      process.env.HOME, { timeoutMs: 40 * 1000, env }));
    if (!out.ok) return { id, rows: [], why: 'list failed' };
    let data: any;
    try { data = JSON.parse(String(out.stdout)).data || {}; } catch (_) { return { id, rows: [], why: 'list failed' }; }
    const rows: EnvRow[] = [];
    if (data.main_domain) rows.push({ title: `${data.main_domain} (main)`, envId: data.main_domain, status: 'active', url: `https://${data.main_domain}` });
    for (const d of [...(data.addon_domains || []), ...(data.sub_domains || [])]) rows.push({ title: d, envId: d, status: 'active', url: `https://${d}` });
    for (const d of data.parked_domains || []) rows.push({ title: `${d} (alias)`, envId: d, status: 'alias' });
    return { id, rows };
  }

  return {
    id: 'cpanel',
    label: 'CPANEL',
    title: 'cPanel',
    script: 'cmd-tools-cpanel.sh',
    detect: (projectDir) => cpanelLinkOf(projectDir),
    linkHint: (project) => `bash cmd-tools-cpanel.sh ${project} --link user@host:/home/user/public_html`,
    consoleUrl: (link) => { const h = (link as any).fields && (link as any).fields.host; return h ? `https://${h}:2083/` : null; },
    jobEnv,
    tokenHint: 'api_tokens (keyed user@host, each token bound to its server) in core/config/plugin.cpanel.settings.yml',
    environments,
    tools: {
      status: { verb: 'cpanel', label: 'Link and domains', icon: 'info', args: [] },
      logs: { verb: 'cpanel-logs', label: 'Last 50 lines of error_log', icon: 'file-text', args: ['--logs'] },
      deploy: { verb: 'cpanel-push', label: 'Deploy with rsync…', icon: 'push', args: ['--push'] },
    },
    pull: {
      db: true, files: true,
      dbArgs: (e) => ['--environment', e, '--pull-db'],
      filesArgs: (e) => ['--environment', e, '--pull-files'],
      noSafetyBackupArg: '--no-safety-backup',
    },
    folder: {
      idPattern: /^[a-z0-9_.-]+@[a-z0-9.-]+:\/.+$/i,
      idPlaceholder: 'user@server.example.com:/home/user/public_html',
      idHelp: 'A cPanel link is user@host:/remote/docroot — the account user, the server, and the site\'s document root on it.',
    },
    menuNote: 'The pulls, the deploy and the log go over SSH with the key in the settings; the API token only lists domains',
  };
}
