# Allure sandbox deployment

Owner approved adapting the server deployment to one container on 2026-11-09.
The local three-container Compose evaluation remains available. Audience: T1,
internal QA team with shared Basic Auth. Autotest workflows remain out of scope.

## Design

Use the pinned official Allure API image as runtime; copy the prebuilt UI from
the pinned official UI image. Serve UI and proxy the loopback-only API through
Nginx on runtime `$PORT`. The platform terminates HTTPS. Only `/healthz` is
anonymous as required by the deployment contract. Allure projects are stored
under `/data/projects`, exposed at the upstream `/app/projects` symlink.
Do not change the sandbox deployment workflow or other projects.

## Tasks and checks

- [x] Implement settings validation, process lifecycle and runtime Nginx/UI config.
  Verify unit tests for missing auth, invalid origins/ports and unsafe usernames.
- [x] Build a pinned multi-stage Dockerfile and a local sandbox-equivalent preview.
  Verify UID 1500, read-only rootfs, `/tmp` 64 MiB, 0.5 CPU, 512 MiB RAM,
  loopback-only API, `/healthz`, auth, UI, attachments/history via integration test.
- [x] Generate separate server credentials in the main checkout `.env` without
  printing values; run the authorized secret sync on clean main.
- [ ] Commit, independent review, fix findings, PR/squash merge; follow deploy.
- [ ] Verify live HTTPS API/UI/auth, attachments, two reports and history.

## Decisions to check

The UI is static: Node is unnecessary in the final image. `/healthz` checks the
API through Nginx. The supervisor stops the whole container if either child dies
and forwards termination to API descendants, including Java. Large uploads and
Java temporary files live under `/data/*.tmp`, not the 64 MiB `/tmp`.
