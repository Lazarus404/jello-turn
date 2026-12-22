# jello-turn

A STUN and TURN server in Jello, a port of xturn. It relays media for WebRTC clients behind NATs, over UDP, TCP, TLS and DTLS, and is configured from one YAML file.

## Running it

```bash
jelloc --out build/jello-turn.jlo
jello build/jello-turn.jlo config.yaml
```

It takes one argument, the config file, and runs until stopped. It writes what it does to standard error, and exits with status 2 and a message when the config is wrong; a bad certificate pair or a missing RFC 5780 endpoint stops it before any listener starts. With no config keys at all it serves plain UDP and TCP on port 3478 on every IPv4 and IPv6 address, with no authentication.

`./test.sh` runs the unit tests. `./scripts/turnutils.sh` runs a black-box check against coturn's `turnutils_*` tools (uclient, peer, stunclient), and `./scripts/bench.sh` compares load against coturn and xturn on the same machine. Both need those tools and `openssl`, and are described at the top of each script.

## Configuration

Every key is optional unless stated.

| Key | Default | Meaning |
| --- | --- | --- |
| `realm` | `turn` | The realm of long-term credentials. |
| `server_name` | `jello-turn` | The SOFTWARE value, and the server name access tokens are made for. |
| `server_ip`, `server_ip6` | none | The addresses the server tells clients it relays from; `server_ip` must be IPv4 and `server_ip6` IPv6. |
| `listeners` | see below | A list of `{transport, secure, host, port}`. `transport` is `udp` or `tcp`, `secure` defaults to false, and `host` and `port` are required. |
| `certificates` | none | `{cert, key, watch_ms}`: PEM files for secure listeners; `watch_ms` (default 60000) is how often they are read for a renewal. |
| `users` | none | A list of `{name, password}`: long-term credentials. A name may not be listed twice. |
| `shared_secret` | none | The TURN REST secret; see below. |
| `access_token_key`, `access_token_uri` | none | RFC 7635: the 32-byte key tokens are sealed under, as 64 hexadecimal digits, and where the authorization server is, which clients without a token are told. |
| `quota` | 0 | The most allocations one username may hold; 0 for no limit. Past it, Allocate gets 486. |
| `relay_port_min`, `relay_port_max` | 49152, 65535 | The range relay ports are taken from. |
| `allocation_lifetime` | 600 | Seconds an allocation lives unless its client asks for longer, up to 600, and a Refresh extends it; a larger value is capped at 600, and a TURN REST or token login bounds it by the credential's expiry. |
| `permission_lifetime`, `channel_lifetime` | 300, 600 | Seconds a permission or a channel binding lives. |
| `rate_limit` | none | `{window, max}`: the most STUN requests one IP may send in a fixed window of `window` milliseconds, after which its requests are dropped until the next window. Relayed media is never counted. The workers of a plain UDP listener share one budget per IP, and a stream or DTLS connection has a budget of its own. |
| `alternate_server` | none | `{host, port}` (port default 3478): where an Allocate the relay ports have no room for is redirected, with 300; without it, or for a request for a reservation, the answer is 508. |
| `other_ip`, `other_port` | none | Together, they turn on RFC 5780 NAT behaviour discovery; see below. |
| `rfc3489_compat` | false | Answers a Binding request that has no magic cookie, as RFC 3489 does. |
| `workers` | scheduler count on Linux (at most 64), else 1 | How many workers serve each plain UDP listener, 1 through 64; see below. `udp_readers` is an older name for it. |

Without `listeners`, the server listens as above, and on port 5349 for secure TCP and UDP (TLS and DTLS) too once `certificates` are given, on every IPv4 and IPv6 address.

Authentication is on when `users`, `shared_secret` or `access_token_key` is set, and off otherwise. With `shared_secret`, a username of the form `<expiry-unix>:<id>` takes the password `base64(hmac-sha1(secret, username))` until that expiry, which is the TURN REST scheme; a name of that form is never looked up in `users`, and one past its expiry is refused; any other name is. A user with an empty password has no key and cannot authenticate. A server run with these environment variables overrides the file, as xturn does: `XTURN_SERVER_IP`, `XTURN_STUN_PORT` (every plain listener), `XTURN_TURNS_PORT` (every secure listener) and `XTURN_REST_SECRET` or `XTURN_REST_SHARED_SECRET`.

```yaml
realm: example.org
server_ip: 203.0.113.10
certificates:
  cert: /etc/jello-turn/turn.example.org.crt
  key: /etc/jello-turn/turn.example.org.key
users:
  - {name: alice, password: secret}
shared_secret: change-me
quota: 10
```

### Certificates

Secure listeners need a certificate that the hostname clients dial is covered by; browsers refuse `turns:` otherwise. Give `cert` and `key` as PEM files. The files are read every `watch_ms`, and a renewed pair, seen on two reads in a row, is used for connections made from then on, leaving open ones as they are, so a renewal takes up to twice `watch_ms`. A pair that does not load at start-up stops the server; one that does not load on a renewal is reported on standard error, and the old one stays in use.

`cert` is the certificate followed by any intermediate certificates, and `key` is its unencrypted private key. RSA and ECDSA P-256 keys both work. The examples below use `turn.example.org` for the server's hostname, and `/etc/jello-turn` for where its files are kept.

#### A certificate from Let's Encrypt

For a server that clients reach by a public hostname, get a free certificate from [Let's Encrypt](https://letsencrypt.org) with certbot. Its standalone mode answers the challenge itself, so port 80 must be free and reachable from the internet while it runs, and the hostname's DNS must already point at the server.

Install certbot:

```bash
sudo apt install certbot     # Debian, Ubuntu
sudo dnf install certbot     # Fedora, RHEL
brew install certbot         # macOS
```

certbot keeps its files where only root can read them, so copy them to where jello-turn can, each time a certificate is issued or renewed, with a deploy hook. Save this as `/usr/local/sbin/jello-turn-certs`, with `turn` as the user or group jello-turn runs as:

```sh
#!/bin/sh
# Copies a newly issued certificate where jello-turn reads it.
set -e
install -d -m 0755 /etc/jello-turn
install -m 0644 "$RENEWED_LINEAGE/fullchain.pem" /etc/jello-turn/turn.example.org.crt
install -m 0640 -g turn "$RENEWED_LINEAGE/privkey.pem" /etc/jello-turn/turn.example.org.key
```

Then make it executable and request the certificate:

```bash
sudo chmod 755 /usr/local/sbin/jello-turn-certs
sudo certbot certonly --standalone -d turn.example.org --deploy-hook /usr/local/sbin/jello-turn-certs
```

certbot remembers the hook, and runs it again after each renewal. The running server picks up the new pair on its own, so it needs no restart.

Renewal works differently on each system:

- **Linux:** the certbot package sets up renewal itself, with a systemd timer (`systemctl list-timers certbot.timer`) or a cron job.
- **macOS:** Homebrew's certbot does not renew on its own. Add a line like this to root's crontab (`sudo crontab -e`):

  ```text
  0 3 * * * /opt/homebrew/bin/certbot renew -q
  ```

  On an Intel Mac the path is `/usr/local/bin/certbot`.

`sudo certbot renew --dry-run` checks that a renewal would work. When port 80 cannot be used, certbot's DNS challenge (`--preferred-challenges dns`, or a plugin for your DNS provider) proves the name without it.

#### A self-signed certificate for testing

On a development machine or a private network, make a certificate yourself with `openssl`. The same command works on Linux, where `openssl` is OpenSSL, and on macOS, where it is LibreSSL. Put every name and address clients will dial in `subjectAltName`:

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -pkeyopt ec_param_enc:named_curve -nodes -days 365 \
  -subj "/CN=turn.example.org" \
  -addext "subjectAltName=DNS:turn.example.org,IP:203.0.113.10" \
  -keyout turn.example.org.key -out turn.example.org.crt
```

Keep `-pkeyopt ec_param_enc:named_curve`. Without it, macOS's LibreSSL writes the curve out in full, and jello-turn refuses that key with `PK - Invalid key tag or value`. For an RSA key instead, replace the two `-pkeyopt` options and `-newkey ec` with `-newkey rsa:2048`.

Browsers and most WebRTC clients refuse a self-signed certificate for `turns:`, unless it is added to the trust store of every machine that connects. So use one only for testing, or where you control the clients.

#### A certificate for trying it on one machine

To try the secure listeners on your own computer, with clients on the same machine, make a self-signed certificate for `localhost`. Save this as `certs.sh` in the folder you start jello-turn from:

```sh
#!/bin/sh
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -pkeyopt ec_param_enc:named_curve -nodes -days 365 \
  -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
  -keyout turn.key -out turn.crt
```

Then run it as yourself, without `sudo`:

```bash
chmod +x certs.sh
./certs.sh
```

It writes `turn.crt` and `turn.key` beside it. Name them in the config:

```yaml
certificates:
  cert: turn.crt
  key: turn.key
```

Paths in the config are read from the folder jello-turn is started in, so start it from that folder too. Under `sudo`, the script would make `turn.key` readable only by root, and jello-turn, run as you, would stop with `File.readText: cannot read turn.key`. To fix a key made that way, give both files back to yourself with `sudo chown "$USER" turn.key turn.crt`.

Clients must dial `localhost` or `127.0.0.1`, the only names the certificate covers, and trust it, as with any self-signed certificate.

#### Checking it

With the server running, check that it serves the certificate and that the certificate covers the hostname:

```bash
openssl s_client -connect turn.example.org:5349 -servername turn.example.org \
  -verify_hostname turn.example.org </dev/null
```

Look for `Verify return code: 0 (ok)`. For a self-signed certificate, add `-CAfile turn.example.org.crt` so that `openssl` trusts it. For the `localhost` certificate:

```bash
openssl s_client -connect 127.0.0.1:5349 -servername localhost \
  -verify_hostname localhost -CAfile turn.crt </dev/null
```

### NAT behaviour discovery (RFC 5780)

RFC 5780 clients ask the server to answer from another address, another port or both, so the server needs four real endpoints: each of its two addresses at each of its two ports. Set `other_ip` and `other_port` and list a plain UDP listener at each of the four, at specific hosts, not `0.0.0.0` or `::`. The two addresses are `server_ip` (or `server_ip6`, by the family of `other_ip`) and `other_ip`; the two ports are that of the first plain UDP listener and `other_port`. Start-up refuses a config that lacks any of the four.

### UDP workers

Each plain UDP listener is served by workers. A worker is one process with its own copy of the listener's socket. It holds the allocations of the clients it hears from, with their relay sockets, and relays both ways itself, so a datagram never passes between processes. The copies share the port, and where the system spreads clients across them, which Linux does and macOS does not, the load spreads too. On Linux the default is one worker per scheduler (one per processor by default, `JELLO_SCHEDULERS` sets it); elsewhere it is 1, and a larger value need not spread the load: macOS may give one socket every client. A worker that ends takes the listener's other workers with it, and the listener is restarted. TCP, TLS and DTLS clients each have a process of their own, and so does each of their allocations.

## What it implements

- [RFC 8489](https://www.rfc-editor.org/rfc/rfc8489) and [RFC 5389](https://www.rfc-editor.org/rfc/rfc5389): STUN, with long-term credentials, SHA-256 and MD5 integrity, USERHASH and FINGERPRINT.
- [RFC 8656](https://www.rfc-editor.org/rfc/rfc8656) and [RFC 5766](https://www.rfc-editor.org/rfc/rfc5766): TURN allocations, permissions, channels, Send and Data indications, dual allocations, and IPv6 relays.
- [RFC 6062](https://www.rfc-editor.org/rfc/rfc6062): TCP allocations, Connect and ConnectionBind.
- [RFC 7635](https://www.rfc-editor.org/rfc/rfc7635): third-party ACCESS-TOKEN authorization.
- [RFC 5780](https://www.rfc-editor.org/rfc/rfc5780): NAT behaviour discovery, when configured.
- [RFC 3489](https://www.rfc-editor.org/rfc/rfc3489): the cookie-less Binding, when `rfc3489_compat` is set.

It follows the RFCs where xturn's quirks differ: a relay port is taken from the configured range, a user's credentials do not expire, and only a Refresh extends an allocation.

## Releasing

A tag that is the version in `jello.json`, such as `0.1.0`, makes a GitHub release with an archive for each of macOS, Linux and Windows, on arm64 and x64, and their `SHA256SUMS`. Each holds the server as a program that runs without Jello. After setting `version` in `jello.json` and pushing it:

```bash
git tag 0.1.0
git push origin 0.1.0
```

`.github/workflows/release.yml` does it, and names what it builds with: `JELLO_VERSION`, a release of [jello-lang](https://github.com/Lazarus404/jello-lang), and the commits of quiver and jello-packet. While jello-packet is private, the repository needs a `JELLO_PACKET_TOKEN` secret, a token that can read it.

## Limits

- **DTLS** is not available on Windows, where the sockets it needs cannot be bound; a secure UDP listener fails to start there.
- **ICMP** errors for relayed datagrams, which RFC 8656 turns into a Data indication, are reported only on Linux; other systems cannot read them.
- **Datagram headers:** the TTL and TOS of relayed datagrams are passed on only where the system reports them, where the platform cannot report them they are not passed on.
- **Channel numbers** follow RFC 8656's 0x4000 through 0x4FFF. coturn 4.6 may pick numbers up to 0x7FFE, which jello-turn answers with 400; send without channels (`uclient -s`) or use a current coturn.
- **Not included:** an HTTP API, plugins, a packet log, MOBILITY-TICKET and reloading the config on a signal (certificates are re-read, the rest needs a restart).
