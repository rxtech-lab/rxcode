# Flowcy authorization for a paired runtime

**M6 contract proposal, 2026-12-28.** The service owners have not agreed to this contract. Keep account linking disabled until Flowcy and RxAuth confirm the deployed endpoints, validation rules and test environment. The review below used local source only. It did not access credentials, providers or production services.

## What the existing services support

| Local checkout and path | Finding |
| --- | --- |
| `github-pm` at `20e2c8f`, `app/api/v1/devices/route.ts` and `lib/services/account-devices.service.ts` | GET and PUT require an existing account session or OIDC sign-in. Registration stores a laptop UUID, name and last-seen time. It issues no credentials. A paired runtime has a public key identity, separate from that UUID. |
| `github-pm/lib/auth/api-token.ts` and `lib/auth/oidc-validator.ts` | Ordinary OIDC validation returns user claims and caches positive results for 30 seconds. Notes delegation has a separate validator, client registration, resource audience and limited scopes. Ordinary sign-in excludes those delegated credentials. Runtime access needs its own authenticated principal and explicit route checks, including revocation checks independent of the ordinary token cache. |
| `github-pm/lib/mcp/oauth.ts` and `app/api/oauth/token/route.ts` | MCP issues grants for specific MCP resources. These do not authorize general Flowcy requests. |
| `rxlab-auth` at `5e30aec` plus working-tree changes, `lib/validations/oauth.ts`, `lib/scopes.ts` and `app/api/oauth/token/route.ts` | The token endpoint handles authorization code, refresh token, client credentials and password grants. No paired-runtime redemption or runtime-specific scopes were found. The existing refresh flow rotates credentials with a grace period. |
| `rxlab-auth/app/api/oauth/revoke/route.ts` | The caller supplies the refresh token and client ID. The route revokes that token. Another signed-in device needs a way to revoke an entire runtime grant by ID without holding Linux credentials. |

The 2026-12-28 recheck of local `origin/main` refs found the same constraints. Flowcy `011584f` registers existing sign-ins and delegates individual tools to cloud agents. RxAuth `855c1c0` still requires the refresh token and client ID for token revocation. Neither checkout establishes a general runtime grant or independent revocation by grant ID.

## Proposed contract for service review

1. **Start with one operation.** Flowcy chooses the exact method, route, response fields, project restrictions and scope for a first read-only operation. An example is reading the name of a single approved project. Default-deny every other operation, including sign-in, device administration and further delegation. Check the account's project access on every request.
2. **Request consent.** Linux creates an expiring request bound to its identity and a proof key held only on the host. The app receives the request ID, public binding, intended project and requested operations over the encrypted pairing. It checks the paired identity and shows the current account, machine fingerprint, scope and duration. Only an explicit approval sends this request to Flowcy using the app's existing sign-in.
3. **Redeem once.** Flowcy or RxAuth binds a short-lived, single-use authorization to the account subject, runtime, proof key, approving peer and approved operations. The app relays only that authorization. Linux redeems directly with the issuer and proves possession of its key. Consume the code atomically, reject replay and require a fresh approval after an ambiguous redemption. The Apple device keeps its own tokens, cookies and passkeys.
4. **Enforce scope.** Issue a separate renewable runtime session. Flowcy validates the issuer, runtime audience, token purpose, grant ID, subject, expiry, proof binding, granted operation and live grant state. Reject runtime credentials on all ordinary account, Notes and MCP paths. Linux also checks the initiating peer's explicit grant and current runtime permissions. New peers receive no inherited access. Store credentials outside journals, workspaces, provider processes, container mounts and diagnostics. Disable the feature where host storage cannot isolate credentials from non-isolated agent jobs.
5. **Revoke independently.** Provide an account-authenticated list and disconnect action keyed by grant ID, usable from another signed-in device while Linux is offline. Revoke the full refresh family and reject subsequent operations immediately, including cached access and in-flight renewal. Linux clears credentials and cached data when disconnected or denied. Other device sessions remain valid.

## Decisions and release checks

- Flowcy must approve the first operation, its project scope, per-peer policy, management routes and the authoritative revocation store. Specify how sign-out, switching accounts and unpairing affect existing grants. Until settled, prevent reuse after any of those events.
- RxAuth must confirm issuer ownership, client registration, proof mechanism, code and session lifetimes, token rotation and recovery after a lost response. Agree on the grant ID shared with Flowcy and failure responses for revoked or expired grants.
- Exercise both Mac and phone approvals on a disposable account. Verify an allowed operation with the app offline, denied routes, mismatched keys and peers, simultaneous redemption, expiry, restart and renewal, account changes, offline revocation and continued sign-in on the original device. Check that no secrets appear in logs or exports. Advertise a runtime capability only after these checks pass.
