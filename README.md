# stack-authelia

[Authelia](https://www.authelia.com), a sign-in server, as a stack for
[homelab-ngx](https://github.com/homelab-ngx/homelab-ngx), set up as an
OpenID Connect (OIDC) provider. It is built from nixpkgs, keeps its accounts
in a YAML file and the rest in SQLite.

homelab-ngx needs no OIDC provider and recommends none. The stacks that take
OIDC settings work with any provider that serves
`/.well-known/openid-configuration`, and this stack is one you can run on the
same host. If you already run a provider, keep it.

This stack does only OIDC. Authelia's forward authentication, which puts a
sign-in in front of an app that has none, is not set up.

## Getting started

1. Add the stack: `homelab stacks add github:homelab-ngx/stack-authelia`,
   or Add stack on the dashboard's Stacks page.
2. To send mail, set the `SMTP_` variables now (see below). Without them,
   Authelia writes each message to a file.
3. Approve the grants and start the stack.
4. Open `https://authelia.<your domain>` and sign in as `admin`. The first
   start made that account with a random password, kept on the host in
   `/var/lib/homelab/appdata/stacks/authelia/root/var/lib/authelia-main/first-admin-password`.

Authelia's session cookie is set for the host's domain, so the stack does
not start on a host without one.

## Accounts

The accounts are in `users.yml`, in `/var/lib/authelia-main` in the stack:
on the host,
`/var/lib/homelab/appdata/stacks/authelia/root/var/lib/authelia-main/users.yml`.
Edit it as root. Authelia reads it again when it changes, with no restart.
An account looks like this:

```yaml
users:
  alice:
    disabled: false
    displayname: "Alice"
    password: "$argon2id$v=19$m=65536,t=3,p=4$..."
    email: "alice@example.com"
    groups:
      - family
```

Make a password's digest on the host with:

```bash
systemd-run -M authelia --pty --wait -q -- /run/current-system/sw/bin/authelia crypto hash generate argon2
```

It asks for the password twice and prints `Digest: ...`. The part after
`Digest: ` goes in `password`. Give `admin` a password of your own this way,
then delete `first-admin-password`. Authelia's
[file backend docs](https://www.authelia.com/reference/guides/passwords/#yaml-format)
list every field.

## Add an OIDC client for another stack

Each app that signs in through Authelia is a client. A client is a secret
variable on this stack whose name starts with `OIDC_CLIENT_`, holding the
client in Authelia's own YAML format. The stack does not declare these, so
pick any name after the prefix. As an example, Mealie in a stack whose
route is `recipes`:

1. Make the client's secret on the host:

   ```bash
   systemd-run -M authelia --wait --pipe -q -- /run/current-system/sw/bin/authelia crypto hash generate pbkdf2 --variant sha512 --random --random.length 72 --random.charset rfc3986
   ```

   It prints a `Random Password`, which goes to the app, and its `Digest`,
   which goes to Authelia.
2. Set the variable, with the app's redirect URL and the scopes it asks for.
   Each app's README names both.

   ```bash
   homelab stacks var set authelia OIDC_CLIENT_MEALIE --secret --value-stdin <<'EOF'
   client_id: mealie
   client_name: Mealie
   client_secret: '$pbkdf2-sha512$310000$...'
   public: false
   authorization_policy: one_factor
   redirect_uris:
     - https://recipes.example.com/login
   scopes: [openid, profile, email]
   token_endpoint_auth_method: client_secret_basic
   EOF
   ```

   On the dashboard, use Add mapping on the stack's Settings page, with
   Secret ticked. The value can be one line: `{client_id: mealie, ...}`.
3. Restart `authelia-main.service` on the stack's page, or
   `homelab services restart authelia-main.service`. Authelia reads the
   clients at start. A variable that is not valid YAML, or has no
   `client_id`, stops the start, and the unit's log names it.
4. In the app, set the issuer URL `https://authelia.<your domain>`, the
   client ID and the random password from step 1.

At each sign-in, Authelia asks the user to allow the scopes the app asks
for. Authelia sends `preferred_username`, `name` and `email` from its
userinfo endpoint, not in the ID token. An app that reads them only from
the ID token needs a claims policy, which this stack does not set up.

`authorization_policy` is `one_factor` (a password) or `two_factor` (a
password and a second factor). Either lets in every account in `users.yml`;
this stack sets up no policy that limits a client to a group. Remove a
client by removing its variable and restarting the service.

A stack reaches Authelia through the host's own address, with no grant.
Authelia's [client docs](https://www.authelia.com/configuration/identity-providers/openid-connect/clients/)
list every field.

## Mail

Authelia sends mail to confirm a password reset or a new second factor.
With `SMTP_ADDRESS` set it sends through that server, using
`SMTP_USERNAME` and `SMTP_PASSWORD` if set, from `SMTP_SENDER`. Without
it, Authelia writes the last message to `notification.txt` in
`/var/lib/authelia-main`, where you read it on the host. A mail server on
the internet needs no grant. One on your network needs an egress grant:
`homelab stacks egress add authelia <address> 587/tcp`.

## Secrets

Authelia needs five keys: `SESSION_SECRET`, `STORAGE_ENCRYPTION_KEY`,
`RESET_PASSWORD_JWT_SECRET`, `OIDC_HMAC_SECRET` and `OIDC_JWKS_KEY` (an
RSA private key in PEM). Each is a secret variable. One you leave unset is
made at the first start and kept in `/var/lib/authelia-secrets` in the
stack, which only root reads. A variable you set later wins over the kept
value.

The storage key encrypts parts of the database. Set
`STORAGE_ENCRYPTION_KEY` before the first start or never: with a different
key, Authelia can't read the database it has.

## Backup and restore

The backup holds three folders. The database copy in
`/var/backup/authelia` is made with SQLite's backup command while Authelia
runs, since a file copy of the live database can catch a write halfway.
`/var/lib/authelia-main` holds `users.yml` and `notification.txt`, without
the live database. `/var/lib/authelia-secrets` holds the keys the stack
made, the storage key among them. Without it, the database copy can't be
read. Keys you set as variables are not in it: the host's own backup of
its settings holds them. The `OIDC_CLIENT_` variables are there too.

To restore, or to move an existing install in:

1. Stop `authelia-main.service` on the stack's page, or
   `homelab services stop authelia-main.service`.
2. Restore the three folders from your backup. Then copy `db.sqlite3` from
   `/var/backup/authelia` to `/var/lib/authelia-main`, owned by the owner
   of that folder. From an existing install, copy its `users.yml` and
   `db.sqlite3` there instead, and set its storage key as
   `STORAGE_ENCRYPTION_KEY`.
3. Start the service.

<!-- manifest:start -->
<!-- Made from homelab-stack.json. Change the manifest, not these lines. -->

Authelia authentication server configured as an OpenID Connect provider.

## Services

- [Authelia](https://www.authelia.com) (`authelia-main.service`): Single sign-on and multi-factor authentication portal for web apps.

## Grants

You approve each of these before the stack starts.

- Route: `authelia.<your domain>` to port 9091 in the stack.

## Variables

| Name | Kind | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `SMTP_ADDRESS` | env | no |  | Your mail server, such as submission://smtp.example.com:587 or submissions://smtp.example.com:465. Unset, Authelia writes each message to notification.txt in its folder instead. |
| `SMTP_USERNAME` | env | no |  | The user name for the mail server, if it asks for one. |
| `SMTP_PASSWORD` | secret | no |  | The password for the mail server, if it asks for one. |
| `SMTP_SENDER` | env | no |  | The From address of Authelia's mail, such as Authelia <authelia@example.com>. Unset, it is authelia@<your domain>. |
| `SESSION_SECRET` | secret | no |  | The key for Authelia's sessions. Unset, the stack makes one at its first start and keeps it. |
| `STORAGE_ENCRYPTION_KEY` | secret | no |  | The key that encrypts Authelia's database, at least 20 characters. Unset, the stack makes one at its first start and keeps it. The database can't be read without it. |
| `RESET_PASSWORD_JWT_SECRET` | secret | no |  | The key that signs password reset links. Unset, the stack makes one at its first start and keeps it. |
| `OIDC_HMAC_SECRET` | secret | no |  | The key that signs OIDC codes and tokens. Unset, the stack makes one at its first start and keeps it. |
| `OIDC_JWKS_KEY` | secret | no |  | The RSA private key, in PEM, that signs ID tokens. Unset, the stack makes one at its first start and keeps it. |

## Backup

The stack recommends these folders. None is backed up until you add it to a backup.

- Database copy: `/var/backup/authelia` in the stack.
- Authelia data: `/var/lib/authelia-main` in the stack.
  - Without `/db.sqlite3*`. The live database. The database copy covers it.
- Generated secrets: `/var/lib/authelia-secrets` in the stack.

A backup run starts `authelia-dump.service` in the stack and waits for it before it copies.

## Health

An update is kept when all of this holds, and rolled back when it does not.

- `authelia-main.service` is active.
- Port 9091 answers at `/api/health`.

Manifest version 1.1, built with nixpkgs `nixos-unstable`. Runs on [homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

<!-- manifest:end -->

## License

MIT, see [LICENSE](LICENSE).
