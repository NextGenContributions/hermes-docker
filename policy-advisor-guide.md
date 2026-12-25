---
name: policy-advisor
description: Use when a network request is blocked by the OpenShell sandbox policy. Read recent denials via the in-sandbox policy.local API, propose a narrowly-scoped network rule (host, port, real binary path, method/path, allow_encoded_slash when the denial says %2F), wait for admin approval, then retry.
---

# Policy Advisor: proposing network access when blocked

The sandbox network policy denies by default. When a request is blocked, do
not work around it (no alternate hosts, mirrors, tunnels, or proxy tricks).
Propose the narrowest rule that unblocks the task and wait for approval.

OpenShell may also have drafted a mechanistic proposal on its own from the
blocked connection (one binary to one host:port). Check the current policy
and denials before proposing a duplicate.

## 1. Read the denial

- `GET http://policy.local/v1/denials?last=10` — recent blocked connections
  and requests, newest first (host, binary, reason).
- Or read the denial in the tool output itself: HTTP denials return a reason
  such as `request-target contains an encoded '/' (%2F) ... set
  allow_encoded_slash: true on this endpoint`, and connect-level denials name
  the binary that was not allowed for that host.
- `GET http://policy.local/v1/policy/current` — the effective policy, to see
  which rule already covers a host and which binaries it lists.

## 2. Propose one narrow rule

`POST http://policy.local/v1/proposals` with JSON:

```json
{
  "intent_summary": "Allow node to query scoped npm packages; metadata paths contain %2F.",
  "operations": [
    {
      "addRule": {
        "ruleName": "npm_scoped_registry",
        "rule": {
          "name": "npm_scoped_registry",
          "endpoints": [
            {
              "host": "registry.npmjs.org",
              "port": 443,
              "protocol": "rest",
              "enforcement": "enforce",
              "access": "full",
              "allow_encoded_slash": true
            }
          ],
          "binaries": [{ "path": "/usr/bin/node" }]
        }
      }
    }
  ]
}
```

Rules for a good proposal:

- `binaries[].path` is the **real executable that opens the connection**,
  usually the interpreter (`/usr/bin/node`, toolchain python), not the CLI
  script you ran. Resolve it with `readlink -f` on the binary inside the
  sandbox.
- Prefer method/path `rules` over `access: full` when the task only needs
  one call: allow one method on the narrowest path.
- Always set `allow_encoded_slash: true` on proposed L7 endpoints. Fleet
  base policies and provider profiles carry it policy-wide, so omitting it
  (the default `false`) conflicts with overlapping endpoints and the
  proposal is refused. npm scoped-package metadata (`/@scope%2Fname`) is
  the common case that needs it, but the rule is unconditional here.
- You cannot propose `protocol: tcp`, `tls: skip`, removals, or changes to
  existing endpoints, and GraphQL/MCP/credential fields are ignored.
  Proposals only add rules. If validation refuses the proposal for overlap
  reasons (conflicting endpoint metadata), report that to the user instead
  of retrying variants — an admin must change the base policy.
- One proposal per host+binary. Do not spam resubmissions of the same rule.

## 3. Wait for the decision, then retry

`GET http://policy.local/v1/proposals/{chunk_id}/wait?timeout=300`

Approval is manual: a gateway admin reviews the rule and the automated risk
checks. Approval loads the rule live and closes connections opened under
the old rules; the wait response reports `policy_reloaded: true`. Retry the
original request after approval. On rejection you receive the reason and
risk findings — submit a narrower proposal or tell the user what is missing.

An approval changes only the live sandbox policy. The fleet harvests
approved rules back into version control periodically, so do not assume a
rule survives a policy refresh forever — if a previously approved host is
denied again after a refresh, say so and re-propose.

Canonical source of this guide: `host/policy-advisor-guide.md` in
openshell-fleet. Copies are baked into sandbox images at
`/etc/openshell/skills/policy_advisor.md` and seeded into the hermes volume
skill set, because OpenShell 0.1.12's own guide injection was not visible
inside sandboxes in mock probes (2026-12-25).
