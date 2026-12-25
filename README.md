# Dispatch

Open source backend for the vehicle software written by Ren Ji: it registers vehicles and software, orchestrates OTA campaigns, proxies remote diagnostics sessions (SOVD, ISO 17978) and distributes signed software packages. Written in Racket with a server-rendered web console and a JSON REST API for agents.

It is the counterpart of the vehicle-side stacks: `powertrain` (SoC, with the `Ota`, `Connectivity` and `Sovd` modules) and `chassis` (MCU, flashed through `powertrain`'s `Ucm`). Packages are built and signed by `machining`; this backend only stores, verifies and distributes them.

**Status: stage 1 in progress (operation table, CLI, CI, the fleet and the software packages are done).** Nothing here is production ready yet. See `docs/roadmap.md`.

Licensed under the Apache License, Version 2.0; see `LICENSE`. You may use, modify and distribute this software under the terms of that licence. It is provided without warranty of any kind.

## What it does

| Area | Content |
| --- | --- |
| Fleet | Vehicle registry (VIN, hardware, current software versions, device certificates), groups and filters |
| Software | Package intake from `machining`, signature check, version and compatibility metadata, storage |
| Vehicle channel | Outbound sessions from the vehicles (TLS with device certificates), signed commands with a sequence, event recording with acknowledgements, a vehicle simulator for integration tests |
| OTA | Campaigns with target selection, batches (canary, staged rollout), scheduling, progress from vehicle reports, pause and rollback |
| Remote diagnostics | SOVD sessions opened through the vehicle's outbound channel, request proxying, session recording, permissions and audit |
| Console | Web console for engineers; the same operations as a REST API for agents |

## Layout

| Path | Content |
| --- | --- |
| `dispatch/` | Operation table, domain modules (`fleet.rkt`, `software.rkt`, `channel.rkt`, `ota.rkt`, `rdiag.rkt`, `token.rkt`, `ed25519.rkt`), storage, HTTP adapters |
| `dispatch/simulator.rkt` | A simulated vehicle used by the integration tests and by `dispatch simulate` |
| `dispatch/web.rkt` | HTTP adapter: REST API, health check, package download |
| `dispatch/console.rkt` | Web console: server-rendered pages over the same operation table |
| `test/` | Unit and integration tests |
| `docs/` | Architecture, contracts with the vehicle, roadmap, agent rules |

## Build and test

Requirements: Racket 9 or later (the main distribution with `db` and `web-server`).

```bash
raco test dispatch/ test/
racket dispatch.rkt --help
racket dispatch.rkt key create --output state/signing.key      # prints the public key for the vehicles
racket dispatch.rkt serve --port 8080 --channel-port 8100 --db state/dispatch.db \
  --packages-dir state/packages --signing-key state/signing.key
racket dispatch.rkt command create --db state/dispatch.db --vehicle vehicle-1 --type check-update
racket dispatch.rkt event list --db state/dispatch.db --vehicle vehicle-1
racket dispatch.rkt simulate --port 8100 --vehicle-id vehicle-1 --public-key <64 hex digits>
racket dispatch.rkt package register --db state/dispatch.db --packages-dir state/packages \
  --public-key <64 hex digits> build/radar-app/2.3.1
racket dispatch.rkt campaign create --db state/dispatch.db --name radar-231 \
  --software-id com.example.radar-app --version 2.3.1 \
  --batches "[{\"name\":\"canary\",\"ratio\":50},{\"name\":\"full\",\"ratio\":100}]"
racket dispatch.rkt campaign start --db state/dispatch.db <campaign-id>
racket dispatch.rkt diag session create --db state/dispatch.db --vehicle vehicle-1 --engineer ren.ji --resource /vehicle/apps/radar
racket dispatch.rkt diag request create --db state/dispatch.db --session <session-id> /vehicle/apps/radar/faults
racket dispatch.rkt token create --db state/dispatch.db --role operator agent-ci   # prints the token once
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8080/operations | jq '.operations[].name'
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8080/operations/vehicle-list
```

`serve` prints the URL of the server and the port of the vehicle channel as its first line; `GET /healthz` answers the backend and contract versions. The same server serves the REST API for agents: `GET /operations` returns the operation table as JSON, `POST /operations/<name>` runs one operation with the JSON body as its input and the role of the bearer token; errors answer with the matching HTTP status and `{"error", "message"}`. `token create` prints a token once (`dpt_` and 64 hex digits; only its SHA-256 is stored), `token list` shows names, roles and the last use, `token revoke` invalidates a token at once. A diagnostic session opens the SOVD service of one vehicle for one engineer: `diag request create` sends one request and `diag request show` reads the recorded answer once its state is `answered`. Without `--signing-key` commands stay queued; with `--tls-cert`, `--tls-key` and `--tls-ca` the channel requires device certificates. `simulate` connects as a vehicle and prints the commands it receives. A campaign assigns the vehicles of the compatible hardware batch by batch; `campaign advance` releases the next batch once the current one is installed everywhere, `campaign show` lists the batches and the per-vehicle progress, and `campaign rollback` reverts the installed vehicles. Vehicles download the images from `GET /packages/<software-id>/<version>/<image>` of the same server (`--download-base` overrides the base URL).

Engineers use the web console at `/console` of the same server: the sign-in page takes an API token, which is kept in an HttpOnly cookie scoped to `/console`; every list, detail and form page (vehicles, groups, packages, campaigns with batch progress and per-vehicle timelines, diagnostic sessions, tokens for administrators) runs the same operations as the REST API, with a CSRF field on every form and the same HTTP status codes on failure. There is no front-end build step: the pages are rendered on the server.

## Related repositories

- `powertrain` (open source, C): the SoC stack whose `Ota`, `Connectivity` and `Sovd` modules talk to this backend.
- `chassis` (open source, C): the MCU stack, flashed through `powertrain`'s `Ucm`.
- `machining` (open source, Racket, to come): builds and signs the packages this backend distributes.
