# Security policy

## Supported versions

| Version | Supported |
| --- | --- |
| `0.1.0` | Yes |
| `main` | Yes |

Fixes land on `main` and ship in the next release.

## Reporting a vulnerability

Please do not open a public issue or pull request. Report it through
[GitHub Private Vulnerability Reporting](https://github.com/William-BnCRocks/turret/security/advisories/new).

Include the version or commit, the target and optimize mode, a script, snapshot or MCP message that shows the problem,
and what you expected to happen.

We acknowledge reports within 48 hours and triage them within 7 days. Then we agree on a fix and a disclosure date
with you.

## In scope

- **Confinement.** A script that reaches the host other than through a registered tool, or that reads or writes memory
  outside its virtual machine. This includes bytecode that passes the verifier but should not.
- **Limits.** A script that gets past its gas, memory, stack or call depth limit, or that crashes or hangs the host.
- **Opaque handles.** A script that reads the bytes of a secret or forges a handle, or a stored secret that appears
  verbatim in a tool result, an error or a wait key.
- **Snapshots.** Bytes that crash the decoder, or that it accepts although they describe an invalid machine. With a key,
  any changed snapshot that is accepted. In the MCP server, a handle that names a file outside the state directory or
  that can be resumed twice.
- **MCP over stdio.** Input that crashes the server, gets past the line length limit, or makes it answer with broken
  framing.

## Out of scope

- What a tool does. Tools are host code and run with the rights of the host.
- Changed snapshots when no key is set. The checksum finds damage, not deliberate changes. Protect the state directory,
  or use `--key-file`.
- Encoded forms of a secret, such as Base64, that a tool returns.
- Access to the server process. The stdio transport has no authentication and trusts the client that starts it.
