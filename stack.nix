{ lib, pkgs, ... }:

# Authelia from nixpkgs' module, as an OIDC provider: users in a YAML file,
# SQLite storage, one instance named "main".
#
# The module runs it as the user authelia-main, with its state in
# /var/lib/authelia-main: users.yml holds the accounts, db.sqlite3 the
# second factors, consents and OIDC sessions (encrypted with the storage
# key), and notification.txt the last message when no mail server is set.
#
# Its secrets come from the stack's variables. One left unset is made at the
# first start and kept in /var/lib/authelia-secrets, which only root reads:
# the storage key there is what opens db.sqlite3, so the two are backed up
# together.

let
  name = "authelia-main";
  stateDir = "/var/lib/${name}";
  secretsDir = "/var/lib/authelia-secrets";
  dumpDir = "/var/backup/authelia";
  runDir = "/run/${name}";
  port = 9091;
  authelia = pkgs.authelia;

  # What changes with the host or the variables, written at each start as
  # root ("+"), since /run/secrets is root's, to a file only Authelia reads:
  #
  # - its address (the route under the host's domain) and the session cookie
  #   for that domain;
  # - the secrets: each variable's value, else a value made once and kept;
  # - the notifier: SMTP when SMTP_ADDRESS is set, else a file;
  # - the OIDC provider, with a client per OIDC_CLIENT_* variable. Authelia
  #   refuses an OIDC section with no clients, so it is left out until the
  #   first one is set.
  #
  # The first start also writes users.yml with one account, admin, and keeps
  # its password in first-admin-password next to it.
  setup = pkgs.writeShellScript "authelia-setup" ''
    set -eu
    umask 077
    value() { if [ -s "/run/secrets/$1" ]; then cat "/run/secrets/$1"; fi; }
    user=$(stat -c %u ${runDir})
    group=$(stat -c %g ${runDir})

    # A secret from its variable, else made once by the command given and
    # kept in ${secretsDir}.
    install -d -m 0700 ${secretsDir}
    secret() {
      if [ -s "/run/secrets/$1" ]; then
        echo "/run/secrets/$1"
        return
      fi
      kept="${secretsDir}/$1"
      shift
      if [ ! -s "$kept" ]; then
        "$@" > "$kept.new"
        mv "$kept.new" "$kept"
      fi
      echo "$kept"
    }
    random() { ${authelia}/bin/authelia crypto rand --length 64 --charset alphanumeric | sed 's/^Random Value: //' | tr -d '\n'; }
    rsaKey() { ${pkgs.openssl}/bin/openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null; }

    domain=$(value HOMELAB_DOMAIN)
    if [ -z "$domain" ]; then
      echo "the host has no domain, and Authelia needs one for its cookie" >&2
      exit 1
    fi

    # The first account.
    if [ ! -e ${stateDir}/users.yml ]; then
      password=$(random | head -c 24)
      digest=$(${authelia}/bin/authelia crypto hash generate argon2 --password "$password" | sed -n 's/^Digest: //p')
      cat > ${stateDir}/users.yml <<EOF
    # Authelia's accounts. Authelia reads this file again when it changes.
    # Make a password's digest with:
    #   authelia crypto hash generate argon2
    # See https://www.authelia.com/reference/guides/passwords/#yaml-format
    users:
      admin:
        disabled: false
        displayname: "Admin"
        password: "$digest"
        email: "admin@$domain"
        groups:
          - admins
    EOF
      printf '%s\n' "$password" > ${stateDir}/first-admin-password
      chown "$user:$group" ${stateDir}/users.yml ${stateDir}/first-admin-password
      chmod 0600 ${stateDir}/users.yml ${stateDir}/first-admin-password
    fi

    # Each OIDC client, read as YAML (JSON is YAML too) and checked here, so
    # a mistake names its variable.
    clients=$(mktemp)
    echo '[]' > "$clients"
    for f in /run/secrets/OIDC_CLIENT_*; do
      [ -s "$f" ] || continue
      if ! client=$(${pkgs.yq-go}/bin/yq -o=json '.' "$f" 2>&1); then
        echo "$(basename "$f") is not valid YAML: $client" >&2
        exit 1
      fi
      if ! printf '%s' "$client" | ${pkgs.jq}/bin/jq -e 'type == "object" and has("client_id")' > /dev/null; then
        echo "$(basename "$f") must be one client, a mapping with client_id" >&2
        exit 1
      fi
      ${pkgs.jq}/bin/jq --argjson c "$client" '. + [$c]' "$clients" > "$clients.new"
      mv "$clients.new" "$clients"
    done

    smtp=$(value SMTP_ADDRESS)
    config=${runDir}/config.yml
    rm -f "$config"
    ${pkgs.jq}/bin/jq -n \
      --arg domain "$domain" \
      --rawfile session "$(secret SESSION_SECRET random)" \
      --rawfile storage "$(secret STORAGE_ENCRYPTION_KEY random)" \
      --rawfile jwt "$(secret RESET_PASSWORD_JWT_SECRET random)" \
      --rawfile hmac "$(secret OIDC_HMAC_SECRET random)" \
      --rawfile jwks "$(secret OIDC_JWKS_KEY rsaKey)" \
      --slurpfile clients "$clients" \
      --arg smtp "$smtp" \
      --arg smtpUser "$(value SMTP_USERNAME)" \
      --arg smtpPassword "$(value SMTP_PASSWORD)" \
      --arg smtpSender "$(value SMTP_SENDER)" \
      '{
        session: {
          secret: $session,
          cookies: [{ domain: $domain, authelia_url: "https://authelia.\($domain)" }]
        },
        storage: { encryption_key: $storage },
        identity_validation: { reset_password: { jwt_secret: $jwt } },
        notifier: (
          if $smtp != "" then
            { smtp: (
                { address: $smtp,
                  sender: (if $smtpSender != "" then $smtpSender else "Authelia <authelia@\($domain)>" end) }
                + (if $smtpUser != "" then { username: $smtpUser } else {} end)
                + (if $smtpPassword != "" then { password: $smtpPassword } else {} end)
            ) }
          else
            { filesystem: { filename: "${stateDir}/notification.txt" } }
          end
        )
      }
      + (if ($clients[0] | length) > 0 then
          { identity_providers: { oidc: {
              hmac_secret: $hmac,
              jwks: [{ key: $jwks }],
              clients: $clients[0]
          } } }
        else {} end)' > "$config"
    rm -f "$clients"
    chown "$user:$group" "$config"
    chmod 0400 "$config"
  '';

  # A copy of the database, made with SQLite's backup API, so a backup never
  # holds it caught halfway through a write.
  dumpDb = pkgs.writeShellScript "authelia-dump" ''
    set -eu
    install -d -m 0700 ${dumpDir}
    db=${stateDir}/db.sqlite3
    if [ ! -f "$db" ]; then
      echo "no database yet"
      exit 0
    fi
    rm -f ${dumpDir}/db.sqlite3.new
    ${pkgs.sqlite}/bin/sqlite3 "$db" ".backup '${dumpDir}/db.sqlite3.new'"
    mv ${dumpDir}/db.sqlite3.new ${dumpDir}/db.sqlite3
  '';
in
{
  services.authelia.instances.main = {
    enable = true;
    # The secrets are in the config file setup writes, not in the module's
    # credential files.
    secrets.manual = true;
    settingsFiles = [ "${runDir}/config.yml" ];
    settings = {
      theme = "auto";
      # Caddy and the health probe reach it on the stack's address.
      server.address = "tcp://0.0.0.0:${toString port}/";
      log = {
        level = "info";
        format = "text";
      };
      authentication_backend.file = {
        path = "${stateDir}/users.yml";
        watch = true;
      };
      storage.local.path = "${stateDir}/db.sqlite3";
      # Each OIDC client sets its own policy (authorization_policy); this
      # one covers the portal.
      access_control.default_policy = "one_factor";
    };
  };

  systemd.services.${name}.serviceConfig = {
    RuntimeDirectory = name;
    RuntimeDirectoryMode = "0700";
    ExecStartPre = lib.mkBefore [ "+${setup}" ];
  };

  systemd.services.authelia-dump = {
    description = "Copy Authelia's database for a backup";
    path = [ pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = dumpDb;
    };
  };

  environment.systemPackages = [
    authelia
    pkgs.sqlite
  ];
}
