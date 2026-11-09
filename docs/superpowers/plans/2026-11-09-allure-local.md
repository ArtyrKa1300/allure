# Local Allure evaluation plan

**Goal:** run the requested Allure 2 service and UI locally without changing the autotest workflow or existing containers.

**Architecture:** isolated Compose project with API, UI and an HTTPS Nginx gateway. Only the gateway publishes a port, bound to loopback. This is a local evaluation; deploying to the sandbox requires a separate administrator decision because its standard deploy supports one container.

**Constraints:** fixed image versions; `/app/projects` volume; `KEEP_HISTORY=1`, `KEEP_HISTORY_LATEST=30`, `CHECK_RESULTS_EVERY_SECONDS=NONE`; shared Basic Auth; no committed credentials; no changes in the autotest repository or sandbox deploy workflow.

## Tasks

- [x] Add Compose, Nginx configuration and local credential/certificate initialization under `app/`.
  Check: Compose validation, Nginx validation, all three containers running, no backend published ports.
- [x] Add an executable integration check using Python standard library.
  Check: HTTPS certificate verification, anonymous/wrong-password rejection, UI configuration, API version, multipart attachments, two reports with history, separate api/web-ui projects, preserved reports after clean-results.
- [x] Document startup, local login, shutdown, update, backup/restore and the boundary with future deployment/CI work.
- [ ] Commit verified changes, request independent review, fix findings and give the owner the local preview for browser acceptance. Do not push/open a PR before owner acceptance.

## Review focus

- HTTPS generated report URLs must preserve the external host and port.
- UI API URL must be the same HTTPS origin; Docker hostnames must not reach the browser.
- Authentication must cover reports and static assets as well as API/UI.
- Cleaning temporary results must leave report archives and history intact.
- Local private key, password file and `.env` must stay outside Git and image build context.
