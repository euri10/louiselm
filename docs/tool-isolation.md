# Zero-authority tool execution

`louiselm-qbr.5.1.1.3` adds one supervisor-owned tool boundary. A command arrives
only on the credential-authenticated Control broker connection. The broker owns
the authorization decision; the Launch supervisor performs confinement. This
component does not authorize arbitrary Agent-originated messages as broker policy.
Real broker capability dispatch remains `louiselm-qbr.5.1.1.5`; the explicit
[delegation component](tool-delegation.md) is `.4`, and installed vendor
integrations remain `louiselm-d6fv.9`.

## Exact integration evidence

The optional Agent registration field `tool_integration` must select
`louiselm.test-tool-integration/1` or `louiselm.codex-acp-integration/1`. Missing
and unknown selections refuse Verified launch. Both contracts require empty
registered arguments and environment; each fixes its launch values in code. The selected release manifest must bind the executable component
`louiselm-tool-test-agent`, and the registered runtime must contain those exact
bytes. Startup arguments and environment must both be empty. Release identity,
executable hash, device/inode, Session and measured Bubblewrap digest are exposed
as `ToolIsolationEvidence::canonical_bytes()` on the authenticated runtime.
The launcher constructs this evidence before startup and checks it against the
kernel-pinned executable before enabling capabilities. A registration name or
an integration's assertion cannot manufacture the evidence.

`louiselm.codex-acp-integration/1` (louiselm-fkdv8) runs the registered runtime
executable (Node) on `codex-acp.js`, which starts the stock `codex` binary; both
files sit at those fixed names in the runtime root and must be registered
adapters. The launcher sets `HOME` and `CODEX_HOME` to the private Session home.
It creates a fresh `config.toml` there before the app-server checks authentication.
The startup Provider uses loopback port 0 so the adapter's automatic title
thread cannot spend a Run request after a successful turn. The worker's
`CODEX_CONFIG` overrides the URL with the Session's broker listener
(`http://127.0.0.1:40773/v1`). Both configurations require no credentials
and set request and stream retries to zero. The launcher omits `DEFAULT_AUTH_REQUEST`
because the pinned adapter's gateway authentication replaces the selected
Provider and drops those limits. The model is `gpt-5.6-luna` at `low` effort
with no MCP servers. The launcher reads no operator Codex configuration.
The evidence binds the adapter, runtime and both configuration inputs.

Its sender is the adapter's child, not the first exec, so Brokered start defers
enrollment (louiselm-g3rvu). The listener is announced at Start with no active
policy, so the kernel denies every send to it. The relay forwards only
`initialize`, `authenticate` and `session/new` lines and holds everything else.
At the first held line the supervisor waits up to the launch timeout for the
measured runtime, then freezes the Session cgroup and requires the
tree to be exactly the adapter plus one direct child running the measured
`codex` inode (Bubblewrap's monitor and leader excluded), pins that child,
enrolls it, activates policy, thaws and releases the held input. Any refusal
ends the Session as a relay failure, with no surviving processes. The installed CI case
`privileged_installed_brokered_codex_chain_enrolls_descendant` runs this with a
Codex-shaped fixture chain. CI also runs pinned stock Codex against a synthetic
brokered Responses endpoint and checks missing-descendant and wrong-ancestry
refusals (louiselm-98wr4).

### Controller-side Agent recipe

The Contained Codex process order is Neovim → `acp-proxy` → the installed
launcher → Node/`codex-acp.js` → Codex. As the operator, the controller starts:

```sh
acp-proxy -- sudo -n /usr/local/lib/louiselm/current/bin/louiselm-launch run
```

The controller must write the canonical LaunchRequest JSON line to stdin first,
then use the same stream for ACP; this is a process recipe, not a working
standalone shell command or an already-wired Neovim Agent configuration. The
launcher never takes arbitrary Agent arguments from this command. Keep
`acp-proxy` outside the sandbox so its ACP logs remain in the operator's normal
state directory for `louiselm-usage`. The proxy can relay and log ACP, but it
cannot read the broker-held Provider key, join the contained process identity,
or acquire a broker grant merely by relaying that stream.

The deterministic Agent is the executable itself, not a runtime wrapper. It
echoes ordinary stdin bytes. A record separator (`0x1e`) introduces a bounded
newline-terminated JSON command or delegation request, which this native process
sends through its own capability socket. Replies use the same framing. It does
not load workspace configuration, plugins or tools, and does not execute commands.
The separately measured `louiselm-tool-test-helper` forwards bounded initial work
through its own isolated channel, subject to explicit [broker grants](tool-delegation.md).
Support for these exact release bytes says nothing
about another Agent, including an adapter that can execute repository plugins
in its own process. System-library trust and host conformance remain the existing
launcher prerequisites; this is not a new claim of continuous code attestation.

## Command and authority boundary

`louiselm.launch.tool-execution/1` binds a command to Session, Run, envelope
revision and a strictly increasing execution sequence starting at one. Admission
requires a running Session with an enabled capability channel, a connected broker
and no pending lifecycle or tool operation. A sequence is consumed before
mechanics; completed, failed and disconnected executions cannot be replayed.
The broker must reconcile uncertain completion rather than assume a lost response
means the command did not run. Commands and returned output are not logged or
included in receipts.

The closed request has no executable, identity, mount, cwd, environment or grant
fields. Its bounded shell input runs through fixed `/bin/sh -c`, with a fixed
PATH, a separate tool home, the Session workspace and read-only system libraries.
The Agent runtime, private home and capability socket are not mounted. Overlapping
Agent runtime/private paths under the tool's system mounts are refused. Network
access is denied and no input or capability descriptors are inherited.

Each execution gets independent mount, PID, IPC and network namespaces. Its host
UID/GID remains the assigned Session identity, but sharing that identity grants
no authority: namespace separation protects private state, and every capability
packet still has to come from the pinned actual Agent process. Even a descriptor
deliberately passed through a workspace socket cannot impersonate that process.
Workspace writes and untrusted returned output are intentional communication,
not trusted Agent configuration. Agent actions influenced by output remain Agent
actions; no prompt-injection immunity is claimed.

## Lifetime and bounds

One tool executes at a time. A command is limited to 16 KiB and thirty seconds;
each returned stream is capped at 4 KiB of decoded UTF-8. Output flooding cannot
starve deadline or cancellation checks. A tool cgroup is nested under its owning
Session, so Session freeze/kill includes it. Interrupt cancels the current tool
before interrupting the Agent. Disposal cancels and joins the worker, proves the
tool tree empty, then disposes the Agent tree. Cleanup failure stays latched and
prevents identity release. No root daemon, runtime wrapper, replacement Agent or
Bubblewrap reaper change is introduced.

Completion follows tool-tree disposal. The lifecycle owner discards completions
from an ended process/connection epoch. A full event queue cannot block a tool
callback that disposal must join: a bounded mailbox owns that completion.

## Verification

The normal crate suite exercises hostile private-file/process/socket probes,
passed-descriptor and descendant denial with an authenticated positive control,
bounded output, timeout cleanup, cancellation before execution, replay/binding
checks and callbacks after Session disposal. Existing transport tests retain
inherited-descriptor and actual-Agent lifetime coverage.

CI additionally requires the production assigned-UID composition, with no skip:

```sh
cargo build --bins --all-features --locked
# In the disposable launcher VM, run the built library test as root:
LOUISELM_REQUIRE_TOOL_ISOLATION=1 <library-test-binary> \
  launch_supervisor::system::tool_integration_tests::privileged_measured_agent_owns_isolated_tool_lifecycle \
  --exact --nocapture
```

Keep the built library test under `debug/deps` and the two binaries under `debug`.
Use [the disposable VM procedure](launcher-vm.md), never desktop `sudo`.
The privileged test checks the real kernel pin, missing/unsupported registration,
workspace execution, nested-cgroup cleanup and refusal after disposal. Passing it
does not install or approve a vendor integration on the maintainer's machine.
