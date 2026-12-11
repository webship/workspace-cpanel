/**
 * A token goes only to the server the settings bind it to (#33).
 *
 * The domains of a linked project are listed with the account's API token, and the user and the host
 * came from the project's own `.cpanel/workspace.yml`: a repository could ship one that names a
 * configured user and any host, and the token went there, with `-k`, on curl's command line. Now
 * `api_tokens` is keyed `user@host`, the link only picks one of those, the certificate is checked
 * unless the host is in `self_signed_hosts`, and the header is read from a 600 file.
 */
import test from 'node:test';
import assert from 'node:assert';
import fs from 'fs';

import { cpanelProvider } from '../src/index';
import { boundToken, selfSigned } from '../src/lib/provider';

test('boundToken: only a user@host key binds a token, and only to that host', () => {
  const map = { 'alice@good.example': 'A', bob: 'B', 'carol@good.example': 'CHANGE_ME' };
  assert.deepStrictEqual(boundToken(map, 'alice', 'good.example'), { token: 'A' });
  assert.deepStrictEqual(boundToken(map, 'alice', 'GOOD.example.'), { token: 'A' }, 'case and a trailing dot do not matter');
  assert.match((boundToken(map, 'alice', 'evil.invalid') as any).why, /bound to good\.example, not to evil\.invalid/);
  assert.match((boundToken(map, 'bob', 'evil.invalid') as any).why, /not bound to a server/);
  assert.doesNotMatch((boundToken(map, 'bob', 'evil.invalid') as any).why, /bob@evil/, 'the hint does not suggest binding to the host the link names');
  assert.match((boundToken(map, 'carol', 'good.example') as any).why, /no token for carol@good\.example/);
  assert.match((boundToken(null, 'dave', 'x.example') as any).why, /no token/);
});

test('selfSigned: only a listed host', () => {
  assert.strictEqual(selfSigned(['Self.Example'], 'self.example'), true);
  assert.strictEqual(selfSigned([], 'self.example'), false);
  assert.strictEqual(selfSigned(undefined, 'self.example'), false);
});

function provider(settings: Record<string, unknown>) {
  const calls: { cmd: string; args: string[]; header?: string; mode?: number }[] = [];
  const api: any = { settings: { read: () => settings } };
  const lib: any = {
    run: async (cmd: string, args: string[]) => {
      const h = args[args.indexOf('-H') + 1];
      const file = h && h.startsWith('@') ? h.slice(1) : '';
      calls.push({ cmd, args, header: file ? fs.readFileSync(file, 'utf8') : undefined, mode: file ? fs.statSync(file).mode & 0o777 : undefined });
      return { ok: true, code: 0, stdout: JSON.stringify({ data: { main_domain: 'good.example' } }), stderr: '' };
    },
  };
  return { p: cpanelProvider(api), lib, calls };
}
const link = (user: string, host: string) => ({ id: `${user}@${host}`, env: null, branch: null, fields: { id: `${user}@${host}`, user, host } }) as any;

test('environments(): a link that names another host gets no token and makes no call', async () => {
  const { p, lib, calls } = provider({ api_tokens: { 'alice@good.example': 'secret-a' } });
  const r = await (p as any).environments(link('alice', 'evil.invalid'), lib, process.env);
  assert.deepStrictEqual(r.rows, []);
  assert.match(r.why, /bound to good\.example/);
  assert.strictEqual(calls.length, 0);
});

test('environments(): a bare user key (before 1.0.15) is never sent', async () => {
  const { p, lib, calls } = provider({ api_tokens: { alice: 'secret-a' } });
  const r = await (p as any).environments(link('alice', 'good.example'), lib, process.env);
  assert.match(r.why, /not bound to a server/);
  assert.strictEqual(calls.length, 0);
});

test('environments(): the bound host gets the token from a 600 header file, never on the command line, with the certificate checked', async () => {
  const { p, lib, calls } = provider({ api_tokens: { 'alice@good.example': 'secret-a' } });
  const r = await (p as any).environments(link('alice', 'good.example'), lib, process.env);
  assert.strictEqual(r.rows[0].envId, 'good.example');
  assert.strictEqual(calls.length, 1);
  assert.ok(!calls[0].args.some((a) => a.includes('secret-a')), 'the token is not an argument');
  assert.ok(!calls[0].args.includes('-k'), 'the certificate is checked');
  assert.strictEqual(calls[0].header, 'Authorization: cpanel alice:secret-a\n');
  assert.strictEqual(calls[0].mode, 0o600);
  assert.ok(calls[0].args.includes('https://good.example:2083/execute/DomainInfo/list_domains'));
  const file = calls[0].args[calls[0].args.indexOf('-H') + 1].slice(1);
  assert.ok(!fs.existsSync(file), 'the header file is removed after');
});

test('environments(): -k only for a host in self_signed_hosts, and a host that is not a host name is refused', async () => {
  const { p, lib, calls } = provider({ api_tokens: { 'alice@self.example': 's' }, self_signed_hosts: ['self.example'] });
  await (p as any).environments(link('alice', 'self.example'), lib, process.env);
  assert.ok(calls[0].args.includes('-k'));
  const r = await (p as any).environments(link('alice', 'self.example/x?'), lib, process.env);
  assert.match(r.why, /no valid host/);
  assert.strictEqual(calls.length, 1);
});

test('the job environment carries the self-signed hosts for the shell side', () => {
  const { p } = provider({ api_tokens: { 'alice@good.example': 'a' }, self_signed_hosts: ['self.example'] });
  const env = (p as any).jobEnv();
  assert.strictEqual(env.CPANEL_SELF_SIGNED_HOSTS, '["self.example"]');
});
