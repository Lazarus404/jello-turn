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

## Limits

- **DTLS** is not available on Windows, where the sockets it needs cannot be bound; a secure UDP listener fails to start there.
- **ICMP** errors for relayed datagrams, which RFC 8656 turns into a Data indication, are reported only on Linux; other systems cannot read them.
- **Datagram headers:** the TTL and TOS of relayed datagrams are passed on only where the system reports them, where the platform cannot report them they are not passed on.
- **Channel numbers** follow RFC 8656's 0x4000 through 0x4FFF. coturn 4.6 may pick numbers up to 0x7FFE, which jello-turn answers with 400; send without channels (`uclient -s`) or use a current coturn.
- **Not included:** an HTTP API, plugins, a packet log, MOBILITY-TICKET and reloading the config on a signal (certificates are re-read, the rest needs a restart).
