# Broker lifecycle and Attention delivery

`louiselm-qbr.5.1.2` owns the full recovery/status integration. This document
describes its implemented authorization, reattachment and projection boundaries.
Operator reconstruction is implemented for the measured synthetic recovery layout.
`BrokerService::session_status` composes the canonical `SessionStatus` consumed
by the installed operator CLI and authenticated Agent self-status relay. These
surfaces do not enable the maintainer's ordinary editor path to create installed
broker Sessions or establish vendor recovery support. The confirmed design in
`louiselm-c0vs` requires broker-owned
recovery evidence backed by trusted supervisor retention proof; a reference
string alone must not authorize disposal. `louiselm-qbr.5.1.2.5` supplies the
retention mechanics below. `louiselm-qbr.5.1.2.6` connects them to authenticated
controller registration and broker recovery admission.

## Serving one rendezvous

`BrokerService::serve_connection` accepts one supervisor and routes it by the
connection's first packet: a launch request starts a new launch, a reconnect
offer reattaches. A running broker cannot know which is arriving, and the two
entry points below each demanded a specific opening packet, so neither could
serve a live rendezvous alone. Any other opening packet is refused without a
response, because nothing correlates one to an unrecognised packet.

`serve_launch` and `serve_reconnect` remain as the single-purpose entry points
the tests drive; all three share the same post-accept transactions.

`louiselm-control serve` runs the installed broker under its dedicated non-root
UID/GID, with no additional group authority, using `/var/lib/louiselm/broker` as its
machine-lifetime state. It also supports read-only `session inspect ID --json`
and explicit offline `adopt-state --confirm`; none accepts caller-selected paths.
The executable must belong to the configured trusted release. Startup
checks the installed authority, private directories and durable identity marker
before opening the broker stores. The supplementary list may repeat the primary
GID, as systemd initializes it; any other GID is refused.

One Control broker serves exactly one operator identity, enforced by
`InstalledBroker::authorize_run`, child authorization and
`LifecycleCaller::Operator`. Multiple operators would require separate broker
instances, identities, sockets and state; a
partitioned multi-operator broker is not supported.

### Explicit installed operator lifecycle

`louiselm-control lifecycle --json` reads one bounded, closed `LifecycleRequest`
from stdin. It supports `park`, `resume` and `disposal`; the record names the
exact Run, Session, authorization, request ID, envelope revision, observed state
and receipt-head sequence. It supplies no caller role, UID, new deadline or
renewed budget. The operator socket authenticates the kernel peer UID against
the installed operator **before** reading input or looking up the Session.

The existing owning Session worker executes the request over its retained
supervisor channel; no second reader, replacement controller or Agent authority
is introduced. Resume uses the same guarded lifecycle service as every other
authenticated operator request. Certification and inspection do not Resume.

Success is canonical `{"Ok": SIGNED_RECEIPT}` on stdout with exit 0, preserving
the actual durable outcome. A policy refusal is canonical `{"Err": PROTOCOL_ERROR}`
on stdout with exit 7; it retains the exact code, state/head context and safe
next action. Transport, authentication and request errors retain the existing
`louiselm.operator-error/1` stderr schema and exit codes 2–6. The client checks
the trusted broker UID, canonical reply and exact receipt/request/action binding.
Signature verification remains the installed broker's responsibility.

A retry names the **same exact request bytes**; a changed request under the same
ID is refused. After signed terminal cleanup, verified retained outcomes can be
read even after daemon restart, without creating an intent or reviving a Session.
This is historical completion, not current liveness; revoked or corrupt history
still refuses. A nonterminal Session without its owning worker is unavailable,
not an invitation to create one. Timeouts or lost replies may leave durable work
unresolved: inspect and retain the evidence, never automatically replay or extend
authority. The queue is bounded and expired queued requests are not executed.

The socket/CLI tests cover closed input, foreign identities, mismatched receipts,
typed refusals and bounded queue expiry. The disposable installed-daemon gate
`inspection::lifecycle::privileged_activated_daemon_operator_lifecycle` additionally
uses the actual CLI and supervisor for Park, Resume, Disposal, exact replay,
restart and conflicting-request refusal. It is not desktop acceptance.

Every launch grant explicitly names `agent` or `fixed_verifier`. The broker
persists that role across restart and returns it under authorization schema 4;
the launcher binds it into signed sequence-zero evidence. A fixed verifier
attenuates the registered network policy to Denied and cannot receive Provider,
Beads, dependency, Skill-request, arbitrary-command or cold-recovery authority.
Ordinary Agents keep their registered policy: missing Provider authority never
silently converts a Brokered worker into a verifier. Fixed execution additionally
requires the approved Run plan, a distinct identity and one-use export/job binding.
It cannot be reconstructed into ordinary Agent authority by cold Resume.

The daemon separates `accept_connection` from `serve_accepted`: each accepted
supervisor gets its own handshake and continuing `step` worker. A silent or
invalid peer cannot hold up another Session's launch. Initial handshakes and
operation responses remain bounded. After a launch consumes an identity, its
supervisor may spend time preparing the Session before sending either startup
receipt; the broker waits for those receipts until the peer closes. The
identity remains reserved until its separate cleanup and receipt requirements
are met. A conformance report's transfer deadline starts when its receipt
arrives. Waiting for the next unsolicited packet on an idle Session likewise
has no deadline; peer closure wakes both waits.

Command approval is optional and retains its original expiry during startup.
If it expires before command authority can be bound, the broker records
`command_approval_expired` and starts the Session without that capability;
other policy, receipt, and audit failures still fail the launch. Failed-launch
receipts remain deliverable, and consumed Run authority is never refunded.

SIGTERM uses Linux's native process termination action. Process teardown closes
all Session descriptors promptly, including workers blocked in handshake or
storage I/O. There is no drain, worker join or synthetic acknowledgement on stop.
Only the existing durable-before-ACK receipt path can acknowledge an outcome;
the supervisor observes Broker loss and reattaches through the same retained
manager listener after restart. The system units below provision the listener;
inspection does not authorize new work. Its independent
Attention worker delivers queued projections without waiting for a Session
connection.

The service uses `StandardInput=socket` to receive its sole listening Unix
`SOCK_SEQPACKET` socket on stdin. systemd passes no `LISTEN_PID`/`LISTEN_FDS`
handover or extra descriptor in this mode. Before starting any threads or
children, the daemon safely clones stdin into an owned, close-on-exec descriptor
and redirects stdin to `/dev/null`, preventing child inheritance of the listener.
`SeqpacketListener::adopt` validates its type and listening state, applies and
verifies credential/buffer settings, and retains close-on-exec. Listener
cancellation wakes the accept worker without
shutting down the socket shared with the service manager, so the manager's
descriptor remains usable across broker close and restart.

`BrokerService::over` composes the existing stores over that listener.
`InstalledBroker::over` additionally checks its kernel-reported path against
the installed rendezvous and uses the same identity and private-directory
checks as `bind`.

`connect_control_broker` and its reconnect path use
`SeqpacketConnector::connect_via_manager`: the listener's `SO_PEERCRED` may
name the installed broker or the root system service manager, while every
packet's `SCM_CREDENTIALS` must name the installed broker UID/GID alone.
An inherited listener retains its creator's peer credentials even when another
identity accepts it; socket ownership is not message authority. Ordinary
`SeqpacketConnector::connect` still requires one pin for both observations.

The socket unit must enable `PassCredentials=true` before connections can queue
packets during broker downtime. Adoption also asserts and verifies `SO_PASSCRED`;
setting it after a packet was queued cannot recover missing credentials.
The VM gate in `installed_socket_tests.rs` uses a root-created listener with
separate non-root worker processes and exercises the production connection and
reconnect paths. It rejects both root and unrelated-UID senders even when they
hold the accepted socket. This is a credential-boundary test. The separate
`installed_daemon_tests::privileged_activated_daemon_serves_launches_and_restart`
gate executes the actual installed binary in a disposable VM's private mount
namespace. It covers simultaneous launches beside a silent peer, storage
failure without an ACK, SIGTERM, retained-supervisor restart, and startup
caller-identity refusals. Attention coverage includes absent endpoint
configuration, receiver outage during launches, pre-start and running enqueue,
wrong-ACK retry, and interrupted delivery retried after restart without a new
Session connection. It requires `LOUISELM_REQUIRE_CONTROL_DAEMON=1`
and `unshare --mount --propagation private`; ordinary Cargo skips it.

The independent `daemon::state::privileged_activated_daemon_upgrades_and_adopts_state`
gate creates real retired-key Session history, upgrades the installation, and
checks public verification, startup directory/marker refusals and explicit
state adoption without changing the receipt bytes. The
`daemon::inspection::privileged_activated_daemon_refuses_foreign_inspection`
gate checks both operator CLI verbs against the unknown Session and foreign
identity matrix. CI runs all three daemon gates serially, each with a
240-second deadline and elapsed timing. Offline upgrade/adoption and repeated
measured CLI startup must not consume the live lifecycle/restart test's budget
(`louiselm-w841i`); all authority, history and refusal assertions remain required.

## System service installation

`skills-core/contrib/systemd/louiselm-broker.socket` and
`louiselm-broker.service` are **system** units. They require a trusted installed
release containing `louiselm-control` and an existing, dedicated non-login
`louiselm-broker` account/group whose UID/GID match the installed launcher
configuration. It must not be the operator, capture-service, or a Session
identity, and must have no additional groups. Do not use a dynamic account:
broker state binds the machine-lifetime UID/GID. For an installation using a
different account name, override `User=`/`Group=` in both units and
`SocketUser=`/`SocketGroup=` in the socket unit with drop-ins
(`/etc/systemd/system/louiselm-broker.{socket,service}.d/*.conf`), never by
editing the unit files.

The units are part of the release: `louiselm-skills` embeds the copies from its
own source, and `launcher install` writes them to `/etc/systemd/system` whenever
their bytes differ. It never reloads or restarts services itself. The binary and its
descriptor-handover contract therefore always come from one release; a
hand-installed older unit cannot start a newer broker (louiselm-v3gl4).
`launcher status` reports `broker_units_stale` when the installed units differ.
After the release and launcher are installed, enable the broker once:

```sh
sudo systemd-analyze verify /etc/systemd/system/louiselm-broker.socket \
  /etc/systemd/system/louiselm-broker.service
sudo systemctl daemon-reload
sudo systemctl enable --now louiselm-broker.socket louiselm-broker.service
```

An upgrade is `release install`, then `launcher install` from the new `current`
release, then `sudo systemctl daemon-reload` and
`sudo systemctl restart louiselm-broker.service`. The running broker keeps its
old process until that restart; confirm afterwards that its restart count stays
unchanged, since a start failure only shows in the restart loop.

The socket owns `RuntimeDirectory=louiselm` at mode 0700 and creates
`/run/louiselm/control.sock` at mode 0600, both broker-owned. Its
`ExecStartPre=/usr/bin/true` starts the execution context that provisions the
runtime directory before binding. `PassCredentials=true` applies before any
packet can queue. The service owns `StateDirectory=louiselm/broker` at mode
0700; systemd leaves the intermediate `/var/lib/louiselm` root-owned, satisfying
the installed broker's ancestor checks. The service also owns the separate
`RuntimeDirectory=louiselm-operator` at mode 0755. The daemon creates
`/run/louiselm-operator/inspect.sock` there at mode 0666: peers can connect to
receive a typed refusal, but only the installed operator UID reaches a request
read or Session lookup. This directory must not replace the private supervisor
rendezvous directory.

The service explicitly sends stdout and stderr to the journal; neither may
inherit the socket on stdin. Direct `louiselm-control serve` invocations without
the listener on stdin fail with a socket-handover diagnostic. The former fd-3
environment handover is unsupported. Socket ownership, queued credentials and
restart buffering remain the socket unit's responsibility.

Both units are enabled: the service runs even without new connections, so
Attention delivery and reconciliation continue. A crash restarts it after
250ms. Stopping or restarting only the service preserves the socket inode and
runtime directory; stopping the socket releases its runtime directory. Durable
state survives either stop. Do not move the supervisor rendezvous directory to
the service, or delete broker state during unit upgrades. The separate inspection
directory is service-owned and is recreated on service start. Startup rechecks identity,
directory permissions, release authority and the durable identity marker.

`sudo env LOUISELM_REQUIRE_BROKER_SYSTEMD=1 python3 scripts/test-broker-systemd.py`
is a disposable-VM-only gate, also run in privileged CI. It exercises these
unit files with real PID 1, substituting temporary paths, an unprivileged test
identity and a socket probe for the daemon. It verifies enablement, ownership,
credential-bearing queued packets, idle crash restart, socket preservation and
durable state, as well as stdin-only handover with separate log descriptors.
The separate installed-daemon gate above covers the measured
binary, launch/reconnect, additional-group refusal and durable receipts; neither
gate claims acceptance in the maintainer's live editor.

## Durable broker identity

Both installed constructors check `identity.json` before opening authorization,
receipt, lifecycle, audit or outbox stores. The closed
`louiselm.broker-identity/1` record binds the broker UID and GID, independently of
the current release. First startup requires an empty state directory and
publishes the mode-0600 marker without replacement, syncing bytes and the
directory before proceeding. A matching restart preserves the marker bytes.

Changed identity, existing state without a marker, malformed or oversized
records, links and non-private marker files fail closed. No broker store is
read or repaired after these refusals. An interrupted initial publication may
leave an unmarked nonempty directory, which also refuses automatic adoption.
Identity mismatch names the explicit adoption command. Missing or corrupt
markers require inspection/restoration; adoption never invents their prior identity.

This marker detects accidental identity reassignment; it is not tamper-proof
against the state owner or root and does not replace signed receipt validation.
The accepted machine-lifetime path is `/var/lib/louiselm/broker`, provisioned by
the system service above.

For a deliberate broker UID/GID change, update the installed authority and unit
identities first. Let systemd provision/re-own the state under the new identity;
the unchanged old marker still refuses startup. Stop both broker units before
adoption, then run the installed, measured executable from the configured
operator's account using existing administrative sudo permission:

```sh
sudo systemctl stop louiselm-broker.service louiselm-broker.socket
sudo -u louiselm-broker -g louiselm-broker \
  /usr/local/lib/louiselm/current/bin/louiselm-control adopt-state --confirm
sudo systemctl start louiselm-broker.socket louiselm-broker.service
```

Substitute the configured broker account if renamed. The command requires the
actual broker UID/GID without additional groups and sudo's canonical `SUDO_UID`
matching the installed operator. Root execution, a foreign operator and absent
confirmation refuse. No automatic sudo permission is installed for this verb;
it does not run through an Agent or the launcher's `run` permission. This trusts
sudo and the broker account, not arbitrary environment input from a Session;
root and the state-owning broker can already alter the marker directly.

The installed broker holds an exclusive directory lock for its lifetime.
Adoption takes the same lock without waiting, refuses active state, and does
nothing if the marker already matches. A changed marker is published atomically
only after a mode-0600 `identity-adoptions/<milliseconds>.json` audit record and
its directories are durable. This machine-scoped `StateIdentityAdoption` decision
names the operator and previous/new UID/GID without inventing Session identifiers.
It records authorized intent: a crash before marker publication can leave that
record alongside the old marker. Preserve it and retry explicitly; an existing
audit filename is never overwritten. Matching retries leave the marker and audit
untouched. Receipt bytes and authorization records are neither rewritten nor
repaired; ordinary receipt-chain verification still applies after restart.

### Identity reuse after disposal

Child authorization and cold Resume reconcile consumed identities against their
authenticated receipt chains. A verified terminal receipt or separately verified
administrative recovery proof releases an identity for another Session. Without
that explicit recovery, Running, Parked and missing histories retain their slots,
including after authorization expiry. A quarantined history always retains its
slot. It does not prevent allocating another free identity; shared trust or storage
failures still refuse allocation. The assignment lock also covers new pending
reservations, so concurrent authorizations cannot reuse one identity twice.

Consumed authorizations and receipt bytes are never deleted or rewritten to free
capacity. They continue to enforce single-use authorization, Session uniqueness
and the Run's cumulative Session ceiling after disposal and broker restart.

### Administrative recovery after a reboot

An explicit operator recovery can recover a consumed authorization with either
no Launcher receipt or an exact valid nonterminal receipt head. It is an
abort-only administrative exception to normal supervisor ownership: it never
adopts, resumes or replaces an old process tree.
Use the exact **authorization ID**, not a process ID or a guessed Session ID:

```sh
sudo /usr/local/lib/louiselm/current/bin/louiselm-launch recover-inspect <authorization-id>
sudo /usr/local/lib/louiselm/current/bin/louiselm-launch recover-arm <authorization-id>
# Operator reboots the machine after the arm command succeeds.
sudo /usr/local/lib/louiselm/current/bin/louiselm-launch recover-complete <authorization-id>
```

These commands require the configured operator's administrative sudo authority;
they are not added to the Agent's fixed launcher sudo rules. The existing
unprivileged broker serves a separate root-authenticated `recovery.sock` endpoint.
Ordinary operator and Agent requests cannot reach this protocol. After an
upgrade, restart the broker as documented above before using the new endpoint.

`recover-inspect` is read-only administrative history, available without the
original supervisor and after broker restart. Its JSON schema is
`louiselm.consumed-recovery.inspection/1`: `binding` identifies the exact original
authorization, consumption digest and receipt head; `receipt_state` preserves
the last receipt's state (or `null` when no receipt was accepted).
`outcome.status` distinguishes `unrecovered`, `disposed` (an authenticated normal
Disposal), and `recovered_after_reboot`. The last includes the independently
verified separate `outcome.proof`; a Parked receipt remains Parked, not Terminal.
Unknown subjects or invalid, revoked, conflicting or unreadable evidence refuse
without printing partial success or sensitive payloads. Inspection does not arm,
fence, clean up, release a reservation, or report current process liveness.
Ordinary live operator inspection still requires a live supervisor; it does not
fall back to this durable history.

Arming verifies the broker's exact consumption and any existing receipt head,
exclusively fences its assigned identity with the existing durable poison marker,
then stores root-owned intent
and the actual kernel boot ID. It releases no broker reservation. A live lease,
unknown marker, conflicting history or failed durability refuses. An interrupted
arm never clears poison; retry the same authorization instead of reconstructing it.

Completion requires a different kernel boot and exclusive identity ownership.
Even if the original crash already rebooted the machine, arm first and perform
another reboot; neither startup nor an expired approval clears the reservation.
The boot change proves that the old launcher and descendants cannot resume;
process absence, expiry, broker restart and an upgrade alone prove no cleanup.
The root owner verifies the protected directory chain and seals any retained
Session directory to root-owned 0700, preserving its bytes and retention records.
Only then does it release the stale lease, preserve an exact recovery payload and
signature, and submit a separate recovery proof under the independent
`louiselm.launch.recovery/1` signature namespace. This is a new authenticated
cleanup fact, without invented Launch/Start measurements or a synthetic Disposal
receipt. The original chain stays byte-for-byte intact. The proof's optional
`binding.receipt_head` names that existing head; absence retains the exact
canonical format of previously accepted receiptless proofs.
The broker verifies its original authorization, consumption digest, receipt head,
identity, operator, boot proof and storage outcome, then durably stores exact bytes under
`receipts/consumed-recoveries` before ACK. Only that verified cleanup permits
later allocation. It rechecks the head under the receipt append lock through
durable admission; a later append is refused. If preparation was signed but not
delivered, recovery binds and preserves its exact root registration; the original signing reference can
complete only after the exact recovery ACK. Unknown exhaustive key history is
retained, never reconstructed to permit private-key deletion.

Lost replies and broker restarts retain exact outcome bytes for retry. A completed
retry only resubmits those bytes, even if another Session now holds the slot.
Terminal, invalid, revoked or quarantined history, a changed receipt head, or a
changed/foreign root registration are preserved and refused, never spliced or
replaced. The root registration digest is distinct from the receipt-head digest.
Consumption, anti-replay, Run counts and the pool size remain unchanged. The
recovery path requires a reboot; there is no same-boot shortcut.

## Broker restart

`InstalledBroker::serve_reconnect` accepts an authenticated supervisor on the
existing rendezvous. It loads the already-consumed launch, re-verifies every
stored signature and binding, and re-establishes durability before returning
the exact checkpoint. Equal prefixes reattach; a supervisor-ahead suffix is
accepted only as continuous, valid signed bytes ending at the offered digest.
Missing interior files, unknown entries, foreign bindings, conflicting heads,
broker-ahead state and invalid signatures fail closed. No history is discarded,
spliced or repaired. Known-Session trust refusals quarantine locally and enqueue
normalized Attention; storage failure cannot produce an acknowledgement.
An ordinary disconnect, closed channel or kernel send/receive failure ends only
that reconnect attempt.
A cancelled peer's queued offer and failed checkpoint delivery are not evidence
of corrupt history. Later attempts still verify the exact signed prefix; protocol,
credential and receipt refusals keep their quarantine even when reported by the
transport. Neither signed grace nor operation deadlines are extended.

The returned Session worker has no reconstructed command/grant authority or
recovery admission. It can receive signed lifecycle outcomes and settle control
state, but it does not reset spent budgets or automatically Resume a Park.
The original short-lived launch authorization is not consumed again or renewed.

### Unverifiable Session history

Installed inspection rechecks stored receipts against their original registered
identity and current public verification authority. Recovery, status, lifecycle,
promotion and continuing broker packets use the same history refusal boundary.
An unreadable, missing recovery chain, malformed, contradictory or unverifiable
history quarantines only its Session. Its exact receipt files are preserved;
links and special receipt files are refused without following or blocking on them.

The broker records a durable normalized failure under `authorizations/history-failures`,
uses the existing lifecycle quarantine, and enqueues `SessionFailed` through the
Attention outbox. Inspection returns the canonical `ReceiptChainInvalid` error
with `InspectReceiptChain` as its next action, without inventing a process state
or returning untrusted measurements. Restoring old bytes or retrying after restart
does not clear that decision. Reporting failures still refuse the operation;
retry completes the existing projection without changing its identity.

The original worker closes its channel on history failure, withdrawing further
broker effects and triggering existing supervisor Broker loss handling. This
does not itself prove that the process tree has frozen or been disposed. Other
Sessions can still inspect and reconnect. Invalid shared public-key authority
remains a broker-wide refusal, as does an invalid identity marker at startup.
The installed isolation gate uses real signing authority and a dedicated broker
UID to exercise these distinctions; it does not establish live vendor cutover.

### Retired private-key completion

The root-owned keyring records every admitted Session's signing lifetime.
The supervisor retains its reference through Park/resume, broker loss and
pending terminal receipts. It completes the reference only after proven
process/identity cleanup, relay quiescence and exact terminal receipt ACK,
after disconnecting its event receiver. Unproven exits leave a live reference.

Completion, signing, admission and rotation share the install lock. Once a
retired key has no live references, cleanup durably forbids further signing,
unlinks only that private key and fsyncs its directory. Historical public keys,
bindings and exact receipts survive restart and upgrade. Missing authority or
stale references never establish completion; revoked keys are excluded from
routine cleanup. See [maintenance and acceptance limits](../skills-core/README.md#retired-launcher-private-keys).

### Compromised launcher keys

An explicit trusted administrator `launcher revoke-key --expected-key-id <id>`
persists compromise separately from retirement. The broker refuses affected
history with `SigningKeyRevoked` and `ContactOperator`, reuses durable lifecycle
quarantine and the Attention outbox, and blocks recovery and continuation.
All receipts under the key are untrusted, irrespective of their claimed age;
their bytes are retained. An old signature or stale status cannot undo revocation.

The installed supervisor independently observes root-owned authority changes,
revokes capabilities before freezing, and retains a local control observation
separately from receipt history. This works even without the broker. Required
mechanical failure remains visible as `failed`; missing/unreadable observation
means containment is unconfirmed. `InstalledBroker::key_revocation` reports the
original key binding and this local observation without verifying compromised
receipts or presenting them as containment evidence. Observations do not prove
current liveness, restore trust, or grant Resume. See the
[administrator command and trust limits](../skills-core/README.md#compromised-launcher-keys).

## Controller loss

The installed broker worker accepts the supervisor's authenticated loss request
only at its exact, reverified durable Park head and original Session/Run/revision.
The supervisor freezes and revokes first, retaining its unresolved loss latch
until settlement succeeds. A Session already Parked uses that existing truthful
head rather than emitting a Parked-to-Parked receipt.

The broker discards the old command approval owner, persists one immutable loss
decision, and durably enqueues normalized local Attention before acknowledging
Disposal. A current broker-owned retained point records recoverable cold Park;
missing, expired or quarantined recovery records abnormal loss instead. Unreadable
or malformed durable state is uncertain and gets no settlement ACK. The old
supervisor then disposes and seals its tree and records the terminal receipt
before releasing the host identity.

Identical requests return the original decision and Attention identity. Retry
re-establishes durability; an expired recoverable decision cannot be renewed or
replayed as usable recovery. A request conflict, store/outbox failure or uncertain
transport leaves settlement unresolved. Capture-service delivery and its ACKs
are not inputs to this decision and can retry independently after an outage.
Cold Park is a retained point, not a Running Session: fresh operator-authorized
reconstruction and its successful load/finalize remain separate obligations.

## Recovery registration and admission

### Cold reconstruction

The authenticated operator calls `InstalledBroker::authorize_cold_resume` with
the disposed source Session and a distinct target launch. The broker verifies
the source receipt chain, recoverable controller-loss settlement and retained
point. It preserves the configured Agent, Run, envelope/revision, Generation,
input manifest, recovery requirement, broker-loss policy and original deadlines.
It durably allocates the source once before issuing fresh target authorization.
Concurrent attempts cannot allocate two targets; an identical retry retains
the exact target and allowance. Interrupted authorization consumption cannot
recreate a pending authorization. A crash can require operator intervention,
but never restores spent authority.

Finite command allowance subtracts direct admitted intents (including uncertain
outcomes) and complete delegated reservations. Delegated executions are not
subtracted again. Uncapped approvals remain uncapped; zero or expired allowance
is withheld. Unavailable bounded accounting withholds that permission and
returns `withheld_command: accounting_unavailable`; independent ACP work may
continue, while governed command steps remain denied. This does not excuse
invalid overall authorization, recovery evidence, runtime or load failures.
The current command schema holds one approved command scope per Session.

The target starts with no broker command owner. On its serialized worker the
controller explicitly Parks it, calls `restore_cold_resume`, then explicitly
Resumes it to perform the exact retained ACP load. Restoration uses the existing
supervisor channel and owned asynchronous storage worker; the broker/controller
never copy protected storage. Exact restore intent and completion records bind
the target's Park head. Before acknowledging restore, the broker registers the
replacement's own retained checkpoint through the same supervisor, with the
original expiry. Its next controller loss must not depend on reusing the consumed
source allocation. Source and target integration digests differ because
they include their Session identity; verified launch receipts instead bind
the unchanged measured runtime, and the target supervisor independently checks
its supported recovery layout.

Only the trusted controller's successful load observation passed to
`finish_cold_resume` enables remaining commands after durable finalization.
Failed/cancelled load durably records failure and clears command approvals; a
later success cannot revive them. The controller retains the authenticated
channel to request Disposal or acknowledge the exited process's terminal receipt
through `step`, then drops the owner. Connection closure alone is not cleanup proof.
Successful replay does not construct another command owner. Broker restart
continues to reattach without restoring live grants or command authority. The
reattached supervisor keeps the Agent capability revoked and reports
`channel_state: revoked` with `last_failure` code `capability_denied`, so status
never promises effects the broker would refuse. An explicit operator Park and
authorized Resume then rebuilds command authority for the same Session from its
durable audit: only the remaining uses (uncertain outcomes stay spent), the
original expiry and continuing sequences, no revived delegated grants, and a
refusal if revocation was ever recorded (louiselm-d6fv.12.5.5.2).
The Resume wire record also carries the broker's last audited direct-principal
sequence. This covers a broker crash after `EffectCommitIntent` but before its
`Authorize` reaches the Launch supervisor. The supervisor may advance by one
only when that exact command is still awaiting authorization. It rejects a
lower sequence, a gap, or an advance without the matching pending command.
Adopting the cursor never refunds the uncertain use
(`louiselm-d6fv.12.5.6`).
After a pre-finalization restart, the controller must revalidate restore and
retention at the original Parked target head before loading and finalizing it;
a changed head refuses that retry instead of recreating admission.
`admit_recovery` checks the replacement's own checkpoint until its original
deadline, but admission alone never recreates capabilities. A loaded record is
historical evidence, not proof of current process liveness or lossless recovery.

This consumer supports only `louiselm.test-recovery/1`. The installed VM tests
`privileged_installed_cold_resume_{finite,uncapped,failed_load,unavailable_balance}`
check sealed-source restoration, fresh authorization, finite/uncapped enforcement,
retry, failed synthetic load and unavailable accounting. CI invokes each exact
test sequentially with its own 240-second deadline and elapsed timing. Keep them
serial because the fixtures share a dedicated test account. Ordinary Cargo runs
skip these privileged fixtures.
Vendor ACP support and desktop activation remain in `louiselm-d6fv.9`.

### Registering a retained point

`InstalledBroker::register_recovery` runs on the existing serialized broker
Session worker. Its `LifecycleCaller::Operator` identity must come from the
trusted local controller boundary and match the original launch controller.
Agent/helper channels and coordinator scopes cannot submit recovery evidence.
The closed `RecoveryRequest` binds the exact launch (including configured Agent,
Session, Run and envelope revision), durable Park receipt head, ACP identity,
operation ID and original absolute expiry. It contains no selected paths.

The supervisor checks that the same tree is idle and Parked, then calls
`RunningAgent::retain_recovery` asynchronously. Completion is returned through
the serialized owner only while its connection, process, state and receipt head
still match. Late callbacks cannot restore disposed state. The broker validates
the returned launch, operation and measured integration against its original
authorization and signed receipts, rechecks current supervisor state, and
persists the evidence before acknowledging readiness.

One immutable operation is allowed per Session. Identical retries revalidate the
protected retained bytes and return the original evidence; conflicting requests
cannot replace the point or extend expiry. A durable pending marker makes prior
evidence unavailable during revalidation and after an uncertain or failed
attempt. Torn records, foreign bindings, expiry and quarantine fail closed.
Capture-service projections and acknowledgements never enter this decision.

The trusted Run controller fixes `GrantRequest::require_cold_recovery` before
launch. Ordinary grants set it to false and remain usable without recovery or
`loadSession`. For required recovery, `InstalledBroker::admit_recovery` must
succeed before controller work dispatch; the broker independently denies command
and delegation requests until registration is durable and refuses new requests
after the original expiry. The controller may initialize the ACP checkpoint
without governed effects, explicitly Park for retention, register, and explicitly
Resume. Registration itself never Parks or Resumes. Existing command approvals
still apply; readiness is no new capability grant.

`InstalledBroker::recovery_readiness` exposes normalized unavailable, expired,
quarantined or ready state for the canonical status consumer. A ready record
proves a retained recovery point, not lossless continuation or a guaranteed
future load. Reconstructed broker Session owners start without in-memory command
admission; durable status alone does not re-enable effects.

Authorized Resume creates a new command-enforcement generation for the same
kernel-pinned Agent. It preserves the consumed dispatch floor and revoked grant
identities; pre-Park permits, helpers and late receive callbacks cannot acquire
the new generation. The deterministic fixture explicitly reconnects its socket
without automatically replaying a possibly executed command (`louiselm-fhh8`).

## Recovery retention mechanics

`RunningAgent::retain_recovery` takes a path-free operation ID, ACP identity and
absolute Park expiry. The installed adapter requires the measured deterministic
Agent and an idle frozen tree, stops owned tools/helpers, and performs bounded
storage I/O on an owned worker. Resume, tool execution and disposal join that
worker; disposal seals the pinned original Session directory before reporting
cleanup success to the identity-lease owner. Failed sealing cannot authorize
identity reuse.

The supported layout is **only** `louiselm.test-recovery/1`, the synthetic
counter protocol in `louiselm-tool-test-agent`. Its closed
`home/recovery.json` checkpoint and `workspace/recovery-counter.json` must agree.
Unknown layouts, missing records, extra fields, mismatched identities, links,
hard links and oversized content are refused. No native Agent support is
inferred from `loadSession`, a directory name or an Agent-supplied claim.

One immutable recovery point per Session is published below the root-owned
`retained-recovery` directory, mode 0700. Only the two selected files and bounded
evidence metadata are copied; unrelated home/workspace files, credentials and
live grants are not recovery material. Evidence binds the exact launch,
operation, integration digest, content digest and original expiry. Identical
retry revalidates the retained bytes, even after source loss; conflicting retry
cannot replace the point or renew expiry. Neither an expired point nor a
partial/corrupt record yields evidence. Expiry rejects use; this component does
not delete Forensics or implement the broader retention janitor owned by
`louiselm-d6fv.5.5`.

The asynchronous mechanical API does not itself authorize registration,
Disposal or Resume. The broker registration path binds its response to the
authenticated supervisor channel and current canonical lifecycle state. `.2` owns controller-loss
settlement and operator-only reconstruction into a fresh authorized Session.
The VM test restores a counter in a fresh measured fixture with a reused UID;
it does not establish a vendor ACP recovery contract or desktop availability.

## Operator inspection

As the installed operator, without sudo:

```sh
/usr/local/lib/louiselm/current/bin/louiselm-control session inspect SESSION_ID --json
```

Success exits 0 and writes exactly canonical `louiselm.launch.session-status/7` JSON to
stdout, without prose or an added newline. Refusals leave stdout empty and write
`louiselm.operator-error/1` JSON to stderr, with `error` and `next_action`:

| Exit | Error | Next safe action |
| --- | --- | --- |
| 2 | `invalid_request` | `check_request` |
| 3 | `broker_unavailable` | `check_broker_service` |
| 4 | `authentication_refused` | `use_configured_operator` |
| 5 | `unknown_session` | `check_session_id` |
| 6 | `status_unavailable` | `retry_inspection` |

The CLI verifies its installed release and pins the daemon's kernel UID before
sending any Session ID. The daemon pins the client's kernel UID before reading
the request or touching Session state. Root, the broker account and Session
identities are not substitutes for the installed operator. This is a separate
daemon-created Unix stream socket, not the manager-created supervisor socket;
its peer credentials therefore identify the actual broker. Frames and queues
are bounded, with a 35-second total exchange deadline and a 30-second worker
reply budget. Reads grant nothing and require no new sudo permission.

Each Session worker owns all receives. It services a bounded inspection queue
between supervisor packets, using non-consuming readiness waits while idle;
operator queries never race another reader or hold a shared registry lock over
I/O. Busy or disconnected Sessions return `status_unavailable`. After restart,
inspection resumes when the retained supervisor reattaches. A known Session
without a live owner also returns `status_unavailable`, even if durable receipts
exist: old evidence is not current authenticated mechanical status. An unknown
Session returns `unknown_session` only after operator authentication.

## Canonical status composition

The same authenticated endpoint also serves explicit historical conformance
inspection:

```sh
/usr/local/lib/louiselm/current/bin/louiselm-control session conformance SESSION_ID --json
```

Success returns canonical `louiselm.operator-conformance-evidence/1`. It includes
the exact Session and Run, immutable `admission`, the actual historical `waiver`
(condition, exclusive expiry and receipt digest), the exact observation `report`
as a JSON string, and the `last_check` retained from the supervisor. The check
includes its original sequence, observation and last-success times, suspension
flag and closed failure condition. Missing report/check/waiver is explicit
`null`; missing or damaged evidence that a receipt actually binds is an error.
An unknown Session and unavailable evidence retain the inspection exit codes
above. Unlike current status, historical inspection works without a connected
supervisor and after restart; it does not establish present process state.

Only the configured operator can use this request. Raw observations are not
added to Agent self-status or ordinary Session status. Responses strip operator,
process, identity-slot and authorization identifiers. The report string preserves
the admitted bytes exactly, including producer observation text; this explicit
local evidence inspection is not a redacted Evidence export for sharing.
Reports remain bounded to 128 KiB; the response permits bounded JSON string
escaping while ordinary requests and status keep their existing limits. The
same exchange deadline covers authentication and transfer. Inspection verifies
retained evidence but runs no probes, renews no timestamp or waiver, and performs
no lifecycle transition or authority change, including on refused reads.

Read `session inspect` for current posture, actual mechanical state and allowed
actions. A historical passing check or a newly successful certification never
means that a suspended Session resumed. The installed conformance acceptance
recipe is maintained in `docs/launcher-conformance.md`.

`BrokerService::session_status` reads authenticated mechanical state through the
existing supervisor channel, then adds the broker-owned fields the supervisor
must not author: detailed Verified posture, conformance admission history,
retained recovery readiness and the lifecycle actions this caller may currently
request.

`LifecycleCaller::allowed_actions` derives that action set from one predicate
shared with `LifecycleCaller::permits`, so status cannot advertise a mutation the
next request would refuse. It reports the mechanically valid transitions out of
the current state, narrowed by caller scope: only operators see Resume, a
coordinator sees only actions on a descendant inside its unexpired envelope, and
an Agent capability channel sees none at any state. A durable quarantine marker
withdraws Resume and leaves every unrelated action intact. A serialized operation
still in flight withdraws all of them, because the status schema rejects a
pending operation advertised alongside an executable action.

`SessionStatus.posture` is the broker-derived, display-only `PostureStatus` in
`louiselm.launch.session-status/7`. Status callers supply no posture verdict.
Each response includes all six dimensions in canonical order, with state,
requirement, bounded evidence references, a typed failure and fixed next action,
and freshness. The aggregate must agree with the dimensions; `Pending` is valid
only during actual initialization. A missing producer is `unverified` with
`evidence_missing` in its failed dimension. A waived dimension never counts as
fully verified. Parsing this record cannot construct trusted `Posture` inputs.

Every response also includes `conformance_admission`, copied from the exact
authenticated launch receipt, separately from current `posture`:

| Historical `status` | Additional fields | Meaning at admission |
| --- | --- | --- |
| `unevaluated` | None | No host conformance evidence was consulted. |
| `certified` | `report_digest` | Passing report that admitted this launch. |
| `waived` | `condition`, `report_digest` (digest or `null`) | Exact operator-approved condition: `missing`, `stale`, or `incomplete`. |

This bounded history grants nothing and remains unchanged after restart or
waiver expiry. `certified` does not mean isolation is verified **now**, and
`waived` does not mean a waiver is still applicable. Without current evidence,
isolation stays failed with `evidence_missing`, `collect_trusted_evidence`, and
no invented successful-check timestamp. Operator and self-scoped Agent status
carry identical admission/posture facts. Status reads neither probe the host nor
renew waivers or rewrite receipts. The required field changes the closed status
schema to `/6`; `/5` responses are not accepted.

The first producer uses the exact authenticated launch/start receipt chain,
bound to the authorized Session, Run, request, revision, installed identity,
release and signing key. The existing receipt store retains original admission
history. The broker loads a private runtime-evidence record at launch or
authenticated reattachment, using the original successful launch-proof audit
time. A missing audit observation has no fabricated success timestamp and
leaves runtime unverified. Current isolation and network use their separate
source-owned producers; neither borrows the runtime verdict.

Network evidence arrives as `SenderGuardActivated` on the authenticated Session
response channel (`louiselm.launch.response/4`), only after the launch supervisor
successfully activates the actual Sender guard policy. Descriptor enrollment
alone is insufficient, including while a descendant initializes or Resume is
pending. The broker binds the observation to the signed guarded Start, exact
Session/Run/envelope/guard revision and its live listener ownership. Reads use
the same evaluator as Attention, require connected Running/Enabled mechanics,
and honor quarantine, Provider holds and wall-clock/monotonic expiry. Closure,
cancelled ownership or a lifted hold invalidate the old observation; duplicate
packets do not renew its successful timestamp. This process-owned proof is not
recreated from receipts after broker reattachment. Status carries a bounded
receipt reference, never socket addresses, namespace identities or credentials.
It does not supply Provider disclosure or establish full Verified posture.

Signed conformance admission additionally binds exact canonical observations
retained by the receipt store. Digest-bearing receipts cannot be acknowledged
without their matching report, and report damage refuses history use and
reattachment. The supervisor transfers bounded, ordered report fragments on the
same authenticated connection before the durable ACK. Gate activation comes
only from protected launcher policy; the broker authorization carries attendance
and exact operator-waiver bindings, never an activation override. The posture
owner retains a bounded `conformance_report` reference
for isolation; it is historical evidence, never primary proof of current host
conformance. Missing current measurements keep the dimension unverified and
retain no invented successful-check time. Raw observations are excluded from
status. The admission and report retention section in
`docs/launcher-conformance.md` describes storage, inspection and pre-cutover limits.

Supply producers construct non-deserializable `SupplyEvidence` from the exact
authenticated Session inputs and matching `DiscoveryProof`, using the existing
supply validators and protected store, policy and registry. This blocking work
belongs on the producer worker. It verifies the managed Generation/view and
policy, the admitted Agent/runtime registration, native controls and the fixed
Provider disclosure independently; it supplies no new runtime verdict.
`InstalledBroker::retain_supply_posture` accepts these bounded facts only for
the worker's authorized request and exact sequence-zero receipt. Foreign,
future, duplicate-time and out-of-order results cannot replace retained facts.
Missing inputs or proof leave the relevant dimensions unverified.

Brokered Provider permission additionally binds the digest of the consumed
`skills-core/src/provider_request/disclosure.json` metadata profile. The broker
retains that identity from its durable authorization at launch or authenticated
reattachment, never from status JSON. A supported profile supplements the
Session-input manifest evidence as `provider_metadata_profile`; it cannot prove
complete disclosure on its own. Unsupported or empty approval fails disclosure.
Ordinary Sessions without a Provider request permission keep their existing
manifest-based disclosure behavior.

The existing notice in human, robot and Session status views identifies the
profile version and exact digest, warns about stable identifiers and cross-Run
linkage, and explicitly makes no anonymity claim. It includes no metadata
values. Controllers use `ApprovedProviderRequests::disclosure_notice()` for the
same safe permission text and bind `disclosure_profile` through the existing
permission policy, including operator-selected auto-approval. Updating profile
bytes requires fresh authorization; budget extensions never update the profile.
This does not enable Brokered operation or introduce a separate approval prompt.

Only references, typed outcomes and observation times enter retained posture;
raw manifests, Provider configuration and instruction contents do not. A later
failed check keeps that dimension's last successful reference/time while
reporting its current failure. Supply and disclosure describe frozen admission
inputs; ordinary updates for future Sessions do not reselect this Session's
Generation or rewrite its signed receipt. Native controls additionally require
the original live confinement and connected broker. Quarantine or a clock before
the observation invalidates the retained proof. These facts have no invented
periodic timeout, and status reads never rematerialize or remeasure them.

Supply facts currently belong to the connected broker Session owner. After
restart they remain explicitly missing until the trusted producer supplies
evidence for the exact original admission again; current preflight selection
cannot stand in for it. This component does not create a vendor observation
source: installed source wiring and actual adapter discovery controls remain
part of `louiselm-d6fv.9`. In their absence, status stays truthfully partial.

Runtime freshness has a `launch` basis: it describes the checked launch proof
for the original supervised Agent lifetime, not a new executable measurement or
continuous conformance assertion. Current terminal/disconnected/quarantined
state, or a clock preceding the recorded check, cannot keep that proof verified;
the original check time and evidence remain inspectable as `invalidated`, with
the typed reason `evidence_invalidated` rather than `evidence_missing`.
Emergency quarantine instead uses `quarantined` for the evidence it invalidates,
with a next action to inspect the quarantine, admit trusted replacement skills
and start a new Session. Status never lifts the marker or authorizes Resume.
The canonical status boundary rejects a live-state claim against a terminal
durable receipt even when its head digest matches. Mechanical progress may
precede a new receipt; terminal history can never be undone by a status reply.
Reading status and restarting the broker do not refresh the proof time. The
status path still reads authenticated mechanical state but runs no evidence
probes, writes no posture decisions, resets no budget and grants no capability.

Launch permission expiry limits initial consumption, not the lifetime of an
already measured runtime. Broker-loss grace remains the supervisor's signed
interval: status consumes its connection state and ordered receipts without
starting a timer. Reattachment before grace expiry may restore the same
launch-backed runtime proof; after signed Park it preserves Park until an
authorized Resume. Neither path restores command grants or recovery admission;
only that later authorized Resume rebuilds the audited command remainder.
Restart revalidates the exact signed chain and original audit timestamp;
unreadable or corrupt proof refuses reattachment. Conformance deadlines,
waivers and quarantine continue to belong to their source-specific producers;
missing producers remain explicitly unverified, with no synthetic expiry.

The maintainer-confirmed design is `louiselm-rn38`. Supply/disclosure retention
is `louiselm-d6fv.6.11`; its installed integration remains `louiselm-d6fv.9`.
Network integration is `louiselm-d6fv.6.13`;
conformance, waiver and quarantine owners retain their existing policies. This
partial status path does not establish the installed Verified cutover in
`louiselm-d6fv.9`.

`SessionStatus.recovery` comes from the broker's durable `recovery_readiness`
record, identically for operators and the scoped Agent. It reports `ready` with
the immutable operation ID and original expiry, `expired`, `quarantined`, or
`unavailable` with `evidence_missing` or `pending_durability`. Missing evidence
includes unsupported Agent layouts and unavailable `loadSession`; advertised
support alone creates no evidence. Pending registration or revalidation cannot
reuse an earlier ready record. Malformed or foreign evidence fails the status
read instead of becoming readiness. Reads grant nothing, renew no expiry, and
do not change ordinary versus required-cold-recovery admission. The record has
no storage paths, ACP identity, raw evidence or capture-service projection.

The authenticated Agent capability channel accepts `louiselm.launch.command/1`
with `operation.kind = "status_request"` and the usual request ID, Session, Run
and envelope revision. The supervisor relays it on the retained broker channel;
`BrokerService::step` dispatches the read when its worker is idle.
`BrokerService::serve_agent_status` is the dedicated single-read entry point.
Both enforce self-scope against the Session's own
authorization and refuse any other subject with `SubjectMismatch` — identically
whether that Session is a live sibling or was never authorized, so a refusal
cannot be used to probe for other Sessions. The answer is the same composition
the operator reads, differing only in the caller-scoped action set, which for an
Agent is always empty. The reply operation is `status_result` with the canonical
`SessionStatus` in `status`, or `status_refused` with a stable `error` code. A
refusal carries only the caller's own subject binding, never the requested
foreign identifier, mechanical state or operator evidence. No command approval
or recovery admission is required to read status on an enabled Agent channel.

The supervisor keeps one pending read and uses its own correlation sequence,
restoring the Agent's request ID on reply. A 60-second relay deadline bounds a
missing reply; status reads neither advance effect sequences nor spend or renew
command authority. Late replies and deadlines cannot complete a newer read,
including after Resume. Tools and delegated helpers cannot request self status.

A status request arriving while the worker already holds another operation is
refused as retryable `OperationPending` by `refuse_nested_status` rather than
served out of order: answering inline would arm a receive competing with the one
already waiting. Note that Park disables the capability channel, so the Agent
path is unreachable while Parked; the operator path still reports the parked
state and offers Resume.

## Lifecycle authority

`InstalledBroker::request_lifecycle` authenticates outcomes with the installed
launcher verifier and uses the existing supervisor lifecycle protocol.
`LifecycleCaller` is a trusted Rust boundary, deliberately not a deserializable
wire role. Operator UIDs must come from authenticated local transport.
Coordinator membership, descendants, revision and expiry must come from trusted
Run policy; Agent-supplied lists do not establish that policy. Agent capability
channels cannot request lifecycle actions. Only operators can Resume.

The broker persists exact request bytes and caller identity before dispatch.
The existing protocol checks expected state, receipt sequence and envelope
revision. A Session can have only one unresolved broker intent. Completed
requests replay their original signed receipt; conflicting request-ID reuse is
refused. Correlated supervisor refusals are durable outcomes too, so a failed
mechanic does not strand the pending intent across restart. Transport failure
is uncertain and must not be recorded as a completed refusal.

The Launch supervisor retains 64 lifecycle failures per Session and reserves
one additional failure each for Park and Disposal. A Disposal that fails
cleanup before reaching Terminal uses the same history as a Disposal that
fails receipt delivery. An exact retry returns the original error without
repeating cleanup. Reusing the ID with different content returns
`RequestIdConflict`. Once the Disposal slot is full, a fresh Disposal returns
`DurabilityUnavailable` without evicting any request. The supervisor still
retries cleanup during shutdown if it retains the process.

Signed authorized outcomes must match a persisted intent before the broker
acknowledges them. The supervisor still owns process mechanics, signing, actual
Agent identity and grant-lifetime revocation. The broker never reconstructs
process authority from a PID, Session membership or a status message.

`InstalledBroker::quarantine` persists the quarantine condition, stops command
approvals through the existing command owner, and requests Park. Its signed
Park outcome proves the mechanical transition. The durable quarantine marker
prevents subsequent Resume. Failed revocation or uncertain transport closes the
connection; that closure alone does not prove process cleanup.

A skill quarantine (`louiselm-skills quarantine exclude|all`) also reaches
running Sessions. On its 1 s idle tick, each Session worker reads the operator's
`quarantine.json` through the installed Admission source
(`/etc/louiselm-broker-admission.json`), with the same ownership and mode checks
as Admission evidence. It checks the quarantine against the Generation pinned
by the Session's signed Launch receipt. When an excluded package is a member,
or that exact Generation is listed for complete exclusion, the worker writes
the quarantine marker, revokes command and tool authority, then Parks the
Session as the Park-only `skill-quarantine` caller. A newly activated Generation
does not remove that marker or restore an existing Session. Other Sessions keep
running. Unreadable evidence
immediately counts as reaching the Session. Invalid installed source configuration
closes the broker channel, invoking the supervisor's broker-loss containment.
Without an installed
Admission source, no skill quarantine is observable here and running Sessions
are unaffected. Markers written for other causes are left to their owners.

## Ordered Attention projection

The broker owns an `Outbox` under its authorization state directory. Producers
bind normalized conditions to authenticated Session/Run identities and retain
one operation UUID for each unresolved condition. A later failure after
resolution needs a fresh operation UUID. Repeated enqueue identities require
identical changes.

Quarantine projects one `skill_unverified` item with code `quarantined` per
Session, replacing its per-dimension posture items. This also works after
restart without retained supply evidence, or while Park is still pending.
Repeated ticks retain the item's identity; Session/Run termination clears it.

`AttentionEndpoint` publishes directly to capture-service through the local
Attention socket. It checks the receiver's kernel UID before sending the
Attention producer capability. The capability file must be a private regular
file owned by the broker UID. Installation must provision socket access and
that broker-owned Attention-only capability; it never belongs in a Session.
The existing operator observer and ordinary Attention mutations remain usable
without a broker projection cursor.

Capture-service accepts an authenticated `project` request, validates its
closed schema, and commits the condition and sequence cursor atomically.
Projection-created conditions are eligible for delivery without Neovim.
Only the next sequence can advance state; identical retries are acknowledged,
current-sequence conflicts and gaps fail, and stale entries never recreate
cleared conditions. The digest covers sorted-key canonical projection JSON.
The shared fixture is `tests/fixtures/broker_attention_projection.json`.

`InstalledBroker::deliver_attention` owns one delivery attempt on a broker
worker. The transport uses an asynchronous completion and an owned thread,
with a 30-second read deadline and bounded frames. The oldest entry stays
pending until its exact sequence/digest acknowledgement is durable. Delivery
failure or compromised projection output cannot authorize a lifecycle action,
rewrite launcher receipts or change capability policy.

`louiselm-control serve` owns one delivery loop for the process lifetime. It
drains successful deliveries in order, polls an empty outbox every second, and
retries failures with exponential delays of 1, 2, 4, 8, 16, then at most 30
seconds. Each transport attempt retains its existing deadline. Session accept
and operation workers never wait for delivery. SIGTERM terminates delivery I/O
with the process; an interrupted attempt receives no synthetic ACK and remains
eligible for exact retry after restart. The receiver's durable sequence cursor
makes a retry safe when it applied an entry before the broker stopped.

Before each attempt the worker reads `/etc/louiselm-broker-attention.json`:

```json
{
  "socket": "/run/louiselm-attention/project.sock",
  "capability_file": "/var/lib/louiselm-attention/producer-capability",
  "receiver_uid": 1000
}
```

This closed record permits only these three required fields. It must be a
root-owned regular file, not a symlink, not group/world writable, and at most
4096 bytes. Both paths must be absolute. The receiver UID is checked against
the connected peer before the private capability is sent. No secret belongs
in this configuration file. Missing or invalid configuration leaves the worker
retrying and Sessions usable; provisioning or replacing the record takes effect
on a later attempt without a daemon restart. Diagnostics report the outage once
and recovery after an actual delivery, without endpoint contents, capabilities
or peer responses. If placing the capability under the broker state directory,
initialize its identity marker on empty state first, then provision the capability.

Capture-service exposes projections and read-only Run lifecycle facts on a separate endpoint. It reads
`/etc/louiselm-capture-broker.json` at startup: a closed, root-owned regular record
that is not group/world-writable, containing `socket`, `broker_uid` and
`capability_sha256`. The
installed socket path is fixed to `/run/louiselm-attention/project.sock`. Missing
policy disables that endpoint; malformed or insecure policy refuses startup.
There is no producer token in the receiver's state or configuration.

The root provisioner derives both identities from the installed launcher's
`public-config.json`: the dedicated broker UID/GID and the operator UID
running capture-service. The operator's primary GID comes from the account
database; it is not a field in the launcher configuration. After updating the
capture binary, run from the repository root:

```sh
sudo python3 scripts/install-broker-attention.py
# At a safe recording/Run boundary, switch service managers as the operator.
systemctl --user disable --now louiselm-capture.service
sudo systemctl daemon-reload
sudo systemctl enable --now louiselm-capture.service
```

Provisioning creates a 256-bit credential at the broker-owned mode-0400 path
above, outside broker state so its first-start identity marker remains intact.
Only its SHA-256 enters the receiver policy. The sender policy contains the
receiver's kernel UID and credential path. Repeated provisioning verifies
existing bytes/ownership without rotation; mismatched or partially written
files refuse automatic repair. Preserve those files and inspect the installed
identities before explicitly replacing configuration.

The provisioner also installs a tmpfiles rule recreating the mode-0711,
capture-owned `/run/louiselm-attention` on boot. It installs
`/etc/systemd/system/louiselm-capture.service` from the shipped capture unit,
with the operator's numeric UID/GID and literal home paths. The process remains
unprivileged, uses the operator's binary and `capture.env`, and retains
`ProtectSystem=strict`, `ProtectHome=read-only` and the same write allowances.
`PrivateUsers=no` under the system manager preserves real root and broker
identities. The hardened per-user manager remaps foreign identities to an
overflow UID on supported hosts; that view cannot authenticate this policy.
Overflow UID 65534 is never substituted for root or a configured broker UID.
Provisioning does not restart services or change explicit capability selections.
Do not run the user and system services concurrently against one store; after
switching, use `sudo systemctl` for service management and verify endpoint
readiness. Existing system-unit bytes must match on repeated provisioning.

The unit grants write access to the runtime directory. The projection socket
is mode 0666 to permit cross-user connection without shared groups or ACL tools;
capture-service checks the peer's kernel UID before reading or sending data,
then checks the distinct producer credential before accepting `project`.
Unknown UIDs are disconnected without a snapshot. Frames are limited to 64 KiB,
connections to 32 concurrent clients, and requests to a two-second deadline.

The existing operator `attention.sock` remains mode 0600, supports its ordinary
mutations and observer snapshots, and rejects `project` even with the operator
token. The producer token cannot authorize those ordinary mutations or Run
lifecycle operations. Its `run_lifecycle` query returns only the exact Run UUID,
durable storage revision and closed lifecycle state; missing/disabled Run storage
is a refusal, never evidence that a Run is alive. The storage revision is not a
capability-envelope revision. The dedicated endpoint has no snapshot or ordinary mutation verbs.
Neither endpoint grants lifecycle, signing or capability-policy authority.

### Durable Skill Admission requests

`GrantRequest.skill_requests` is an optional, explicit permission on the existing
broker launch authorization: sorted intended Agent names, independent `allow_run`
and `allow_supply` flags, and an absolute `expires_at_ms`. Unset grants no request
permission; omitted `allow_supply` defaults to false. Cold reconstruction
does not inherit this permission into a replacement Session.

For Sessions launched under an approved Run, `RunEnvelope.skill_requests` must
also explicitly authorize the request permission; missing or null denies it.
The child grant may narrow the Agent set, disable either scope flag, or shorten
the request expiry. It cannot enable a scope the Run did not approve, and the
Run's request permission cannot outlast its envelope.

The authenticated Agent channel accepts `skill_request` with a stable nested
`request_id`, subject kind (`session`, `run` or `supply`), sorted unique canonical
package digests and intended Agent names. The supervisor owns relay correlation;
the broker derives all subject IDs and the envelope revision from its retained
authorization and checks current Session mechanics and permission lifetime.
A new Run request also requires a current authenticated lifecycle observation.
Supply requests require explicit `allow_supply`; Run permission does not grant it.
Their stable local subject is the authenticated operator's UID, encoded as a
canonical nonzero decimal `u32` within this installed broker's domain. The Agent
supplies neither an approval nor a foreign subject ID. Operator inspection
returns the explicit scope and originating Session and Run IDs from the protected
request record, even after the origin ends.

A Supply `skill_request` may include an optional `profile` string beside
`request`. Send the exact UTF-8 text of `PROFILE.md`, including frontmatter
declaring `type: louiselm/operator-profile`, up to 8192 bytes. Include its
canonical single-file, non-executable manifest digest in `request.packages`.
The channel accepts no candidate path. Omit `profile` for digest-only requests.
An attachment conveys no authority for any additional package or Agent.
The measured test Agent exercises this transport. Vendor integration is separate.

The broker syncs the private untrusted bytes under the operation UUID before
publishing the request. The record binds their package digest to the authenticated
origin, operator and exact request. Pending retries require identical bytes,
including line endings. A retry cannot add or drop an attachment. Only the
authenticated operator can retrieve it via `louiselm.operator-skill-profile/1`
with `operation_id`. Review it with `louiselm-skills dossier PROFILE_DIGEST
--skill-request OPERATION_UUID --store /var/lib/louiselm-skills --review-depth read`.
The installed operator tool checks the digest and packages the candidate under
the embedded policy. The broker has no write access to this store.

Restart replays pending projection intent and removes unpublished copies.
Rejection, cancellation, independently verified approval and signed batch
supersession remove the broker copy after the durable outcome. Restart retries
interrupted cleanup. An uncertain signing attempt retains pending bytes.
Terminal retries return metadata without recreating the copy. Cleanup neither
erases media securely nor removes packages from the operator store.

Before a successful reply, the broker persists exact content, a random stable
operation UUID and the existing outbox's `skill_approval_pending` intent with
fixed `admission_required` code. Packages, Agent names and prose never enter that
projection. A batch creates one item. Exact retries retain the operation and
terminal outcome; changed content requires a fresh request ID. Accepted retries
need no new receiver connection. No discovery scan or standalone Admission
creates a request.

Use the existing UID-authenticated operator endpoint (no sudo or live editor):

```sh
louiselm-control skill-request inspect OPERATION_UUID --json
louiselm-control skill-request reject OPERATION_UUID --json
louiselm-control skill-request cancel OPERATION_UUID --json
```

Reject/cancel persist an immutable terminal outcome and enqueue an exact clear
before replying when no linked signing attempt has been reserved. Contradictory
terminal decisions refuse; explicit resubmission uses a fresh operation. Signed
Session termination cancels only that Session's requests. Capture-service's durable
`disposed` Run fact cancels only that Run's requests; Session termination never
substitutes for Run termination. Supply
requests survive both terminations, editor exit and broker restart, settling only
through exact signed Admission or explicit operator rejection/cancellation. New
requests still require a live authorized origin. Park retains all scopes.
The independent delivery worker reconciles terminal subjects after restart
and repairs interrupted projection intent. Unavailable Run facts retain pending
state and cannot block other subjects' local cleanup.

This path grants no Admission, Resume, envelope expansion or Session replacement.
The cross-crate gate
`python3 scripts/test-skill-requests` exercises the actual broker handler/outbox
and disposable capture-service through separate processes, including broker and
receiver restart, Park, Run disposal, durable supply batches and signed approval
after the originating Session ends, with fresh headless Neovim views. Crate tests
cover policy/refusal, operator decisions, storage crash windows and late relay
replies. These gates do not certify the maintainer's installed vendor launch path.

### Withdrawal Attention from current and retained supply

The existing read-only Admission source also supplies the broker's independent
Attention worker with protected current-Generation, quarantine, Endorsement and
local endorser evidence. Reconciliation runs without a Session or editor and
catches imports made while the broker was unavailable, including imports made
automatically by packaging. The skills CLI writes evidence; capture-service
continues owning Attention state and delivery.

Each affected package/withdrawal-record digest pair produces one
`endorsement_withdrawn` item on the operator's stable supply subject. A member
whose review relied on the withdrawn evidence has `relied_on` urgency; an exact
package withdrawal by a currently trusted endorser has `subject_only` urgency.
The stronger applicable urgency wins. Retries, restarts and unchanged evidence
retain the item's operation identity and do not send periodic reminders. A
resolved condition that recurs receives a new operation identity.
Episode state is bounded to 4,096 conditions and a 16-MiB snapshot; exhausted
storage or outbox bounds report failure rather than silently dropping conditions.

Neovim shows the package and withdrawal digests, bounded local endorser label
(or signer fingerprint), urgency and a fixed suggestion to review and consider
quarantine. Attention carries no candidate/profile prose, Dossier diff, private
path or executable next-action command. Withdrawal reconciliation does not
change Admission, the Generation, Verified posture or quarantine.

Current effective supply and retained Sessions' actual Agent-scoped Instruction
views contribute to the same condition. The broker binds each retained view to
its consumed launch authorization and verified receipt chain; skills-off and
other Agents' members do not contribute. Park preserves the pin. Replacing the
current Generation cannot clear an item while a qualifying retained view remains
usable. Verified Disposal or consumed-launch recovery, Session quarantine, and
package/Generation quarantine remove the corresponding uses. Removing the last
relied-on use can downgrade urgency without replacing the continuous condition.
Removing every qualifying use, or withdrawing its only subject-only trust,
clears the exact condition. An acknowledged item stays unresolved
while its evidence still qualifies. Unreadable, unsettled, malformed or
unverifiable evidence fails reconciliation and retains prior Attention; it never
proves that a condition resolved. Disappearance of an active condition's withdrawal
evidence or a previously observed local endorser layer also fails reconciliation
after broker restart. A missing previously observed Session or an orphaned receipt
chain is also a failure, never proof of disposal. Bounded Session inventory stays
serialized with launch consumption through the supply observation, preventing a
new pin from being missed during a Generation replacement.
A source that has never exposed a local layer can still prove recorded reliance
using the retained signed Endorsement.

The cross-crate Skill-request gate additionally follows real signed withdrawals
through broker reconciliation, capture-service and fresh headless Neovim views.
It covers offline/packaging import, both urgencies, restart and duplicate import,
failed-read retention, trust changes, recurrence, unrelated Generation changes
and operator quarantine. Its retained-pin scenario covers parked duplicate pins,
restart, urgency downgrade with continuous identity, unrelated current supply,
and last-reference Disposal. Offline broker fixtures additionally cover Agent and
operator scope, withdrawn-base reliance, consumed recovery, missing or forged
evidence and concurrent launch consumption. Installed human acceptance remains
on `louiselm-d6fv.8.12`.

### Resolving a request through Skill Admission

The administrator may explicitly enable read-only evidence access:

```sh
sudo python3 scripts/install-broker-admission.py --store /var/lib/louiselm-skills
```

The store must already exist, have trusted-release provenance and enrolled trust,
and be owned by the installed operator. Keep private signing keys outside it.
Ancestors must not be writable by other identities; the broker also needs traversal
access. A private home is not a suitable shared-store location. Provisioning reads
installed identities, shares only package/public trust/Generation evidence with
the dedicated broker group, and pins the exact store and trust domain in root-owned
`/etc/louiselm-broker-admission.json`. Staging inherits the group without allowing
broker traversal. Atomic trust/Generation replacements preserve opted-in read
permissions; ordinary stores retain private files. No store is promoted, no key is
enrolled, and no signing secret is shared. Stop writers while provisioning.

With that configuration installed, the operator can run:

```sh
louiselm-skills generation admit --store /var/lib/louiselm-skills \
  --member PACKAGE_DIGEST:read=codex --key /private/signing-key \
  --skill-request OPERATION_UUID --robot-json
```

The supplied `--member` values and literal Agent scopes must exactly match the request. The linked
path uses the embedded policy; caller-selected policy or trust roots cannot expand
it. The operation UUID is covered by the Generation signature. Repeating the same
linked ceremony recovers those signed bytes and completes uncertain registration
without signing again. Changing its members or review depth fails. A retry
retains the original Endorsement evidence and can finish a pending mirror
write only for that same Admission.

For an Operator profile, review its Dossier before Admission and pass the actual
configured Agent registry using `--registry DIR`; the profile must reach every
Agent in that registry. Pass the Dossier's `review_digest` as
`--reviewed-profile-dossier DIGEST` for the initial ceremony. A changed Dossier
is refused under the Admission lock; review it again before signing. A retry of
an already signed ceremony does not require this digest. The Dossier must use
the ceremony's review depth and policy, with no optional Assessment selection.
The Dossier binds the reviewed Generation as well as the profile diff. Review
again if the Generation changes, even when the profile bytes stay the same.

For a request containing only an Operator profile, supply just that profile.
Admission carries forward every Skill from the verified active Generation
under the same policy, preserving its exact package, literal Agent list and
review evidence. The broker independently checks the signed predecessor,
replacement Dossier and full successor membership. Retrying uses the original
signed predecessor. A newly configured Agent outside a pending request's scope
requires a separately authorized replacement and review.

Other requests still specify the complete Generation with one Agent scope for
all requested packages. An explicit profile-plus-Skills batch must preserve
each existing Skill and its scope.

Immediately before a new linked signature, trusted Admission asks the broker to
durably reserve that single attempt. The reservation and terminal decisions use
the same broker lock: an earlier rejection, cancellation or applicable subject
end prevents signing. Once the reservation wins, later terminal decisions leave
the request pending while the broker checks independent signed evidence. A lost
reservation reply, failed signer, crash or uncertain write does not authorize a
second signature or a cancellation; it stays pending until evidence is reconciled.
An already persisted signed Admission can be recovered without signing again.
This ordering applies to the installed linked CLI for Session, Run and Supply
requests, including one request containing multiple packages. For an explicitly
composed profile candidate, repeat `--source-request OPERATION_UUID` to reserve
its independently submitted Supply requests along with the batch request. A
source rejected or cancelled before reservation invalidates that batch; after the
reservation wins, each source remains pending until the broker verifies the signed
batch and records it as `superseded` with the resulting Generation. Profile bytes
and paths do not enter Attention or push payloads. Preparing and
transferring candidate bytes remains separate work (`louiselm-d6fv.15.12`).
Standalone Admission has no broker request to settle.

The broker's independent reconciliation worker reads the configured evidence under
a shared read-only trust lock. It verifies the signature, persisted approval index,
exact packaged bytes and Agent scope, and confirms file/directory durability. It
refuses an activation recovery journal; only the skills tool can repair supply.
It then persists the approved Generation identity, terminal outcome and exact
Attention clear intent before reporting approval. Delivery outages leave the clear
queued, and restart reconciles the same operation. A verified signature wins over
later rejection, cancellation and subject termination; completed supply is never
rolled back by delivery failure.

`approved` means signed and persisted, including `pending_witness`; it does **not**
mean witnessed, activated, usable or fully Verified. Existing Instruction views,
launch authority and operator Resume remain unchanged. Operator inspection remains
read-only. CLI output therefore may initially report `pending` or an unavailable
broker alongside a successful global Admission; retry inspection, not a new request.
Unlinked `generation admit` keeps its original output and needs no broker or Attention.

`scripts/test-broker-admission.py` runs the actual CLI and broker handlers across
distinct UIDs inside an explicitly enabled private mount namespace. It covers
unset/standalone operation, opt-in read-only provisioning, broker loss after
preflight, and restart resolution without access to a signing key. It uses disposable
software keys and test-only provenance, not hardware or live desktop acceptance.

`scripts/test-broker-attention.py` runs under a private mount namespace in a
disposable VM with `LOUISELM_REQUIRE_BROKER_ATTENTION=1` and
`LOUISELM_TEST_CAPTURE` pointing to the built capture executable. CI runs it
with root solely inside that isolated fixture. It exercises the actual CLI and
provisioner across distinct UIDs, unset policy, credential and identity denial,
idempotent provisioning and delivery, receiver restart and permission drift.
`scripts/test-capture-systemd.py` separately runs the provisioned service through
the VM's real system manager, with `LOUISELM_REQUIRE_CAPTURE_SYSTEMD=1` and the
same capture binary variable. Run it as root in an explicitly disposable VM,
outside a private mount namespace so PID 1 sees provisioning. It refuses existing
authority, policy and service files. CI requires it to prove root/peer identity,
read-only filesystem hardening, cross-UID credential checks, operator-socket
isolation, restart, absent policy and rejection of malformed/untrusted policy.
The daemon VM gate still uses a synthetic receiver for its independent lifecycle
checks; these gates do not claim installed desktop or phone acceptance.

The initial outbox retains at most 4096 entries and refuses further enqueue at
that bound. History is not silently truncated and sequences never reset on
restart. Lifecycle request history has the same explicit bound per Session.

## Waiting posture Attention

With `attention.enabled = true`, `:LouiselmAttention` opens a live view of
capture-service's durable items, including exact posture failure codes,
Session/Run identities and operation IDs. `q` closes the subscription. Reopen the
command after a service outage to reconnect. The view cannot approve, waive or
Resume a broker condition; broker delivery continues while Neovim is absent.
Unset configuration leaves the command disabled.

For a Session turn with confirmed stopped evidence, `d` dismisses the selected
card and `D` dismisses all confirmed stopped turns. Unknown Sessions and other
Attention kinds are left alone. `R` displays matching older recorded results
without starting a Session, then marks those exact displayed results seen if
the records and inbox generation are still unchanged. `i` returns to the inbox.

After a crash, an ordinary local turn recorded on a previous kernel boot of
the same machine is also dismissible. The exact turn key protects any later
turn after resume. This rule never substitutes for broker cleanup evidence.
Suspend and wall-clock changes do not count as a reboot. For a legacy turn
without proof, open the matching Session once with `:LouiselmResume!` to
mark it seen.

On editor exit, the editor retains unread turns and waits up to one second
across all Sessions. Each needs local Disposal and observed process exit.
For a Contained Session the installed launcher must also confirm the exact
single-use launch on its private stderr pipe. The relay discards Agent stderr.
After the Control broker durably acknowledges the signed Disposal and cleanup
finishes, the launcher writes one line with `LOUISELM_DISPOSAL/1`, the canonical
launch request SHA-256 and the signed receipt SHA-256, separated by spaces.
Both digests use 64 lowercase hex digits. The editor accepts only a complete
matching frame and successful launcher exit. Capture receives the ordinary
private handoff for that broker Session's exact unread ACP turn. Phone actions
still require an approved root and Agent for dismissal. Missing, stale, failed
or late broker proof leaves that turn unknown without blocking confirmed peers.

`scripts/test-skill-requests` exercises trusted request and verified Admission
handlers, dimension failures, waiver expiry/revocation and the Neovim view across
real disposable sockets. Its expected frames come directly from actual broker
outbox entries, not Agent text or prospective preflight snapshots. The older
UI-only skill-producer methods have been removed; ordinary UI Attention remains.

The broker's Session worker evaluates its retained validated evidence once per
second, independently of status reads and Neovim. Only Parked or
conformance-suspended Sessions start posture Attention episodes; an ordinary
running Session with partial posture creates none. Each failed dimension gets
its own durable operation UUID and exact `skill_unverified` code. Items remain
Session-scoped, with `linked_run_id` when the launch names a canonical Run UUID;
they are never merged into a Run-wide posture verdict.

Repeated checks preserve the operation and its original creation time. A code
change updates that operation; verified evidence or a currently applicable
waiver clears only its dimension. A later failure while waiting starts a new
operation. Leaving the waiting state does not erase an unresolved failure.
Park preserves conditions. Session Disposal or an authenticated terminal Run
clears the affected Session conditions and prevents late observations reopening
them, without clearing sibling Sessions in another Run or changing Admission.

Bounded private `authorizations/posture-attention` records persist episode state,
terminal markers and exact pending outbox changes before publication. Restart
replays unfinished enqueue intent idempotently; direct capture-service delivery
uses the existing ordered outbox. Receiver absence or rejected delivery never
changes the posture, waiver decision or authorization. The installed daemon gate
checks waiver expiry creates conditions without a UI/status request and Disposal
clears them. Desktop activation remains separate.

## Interactive live conformance waivers

The installed operator socket accepts an explicit, Session-scoped exception for
missing, stale or incomplete host certification. It refuses unattended Runs,
containment failures, unreadable evidence and missing mandatory controls. The
Agent socket cannot approve exceptions. This does not change other posture
dimensions, the capability envelope, Skill Generation or admission history.

```sh
louiselm-control session conformance SESSION --json
louiselm-control waiver inspect SESSION --json
louiselm-control waiver plan SESSION --json < proposal.json
louiselm-control waiver apply SESSION PLAN_DIGEST --json
louiselm-control waiver result SESSION PLAN_DIGEST --json
louiselm-control waiver revoke SESSION RECEIPT_DIGEST --json
```

`proposal.json` has exactly `request_id` (a Session-local retry identity),
`condition` (`missing`, `stale` or `incomplete`), `rationale` (nonempty, at most
1024 bytes, no control characters), and `expires_at_ms` (exclusive Unix
milliseconds). Rationale enters through bounded stdin, not command arguments,
and stays in private broker records and authenticated operator replies.

Planning grants nothing. Review the returned `plan`, then apply its exact
`digest`. Its binding includes the launch identity, operator, current condition,
envelope revision, lifecycle receipt head and prior waiver revision. State
changes or a competing approval invalidate a preview. Approval is persisted
before delivery to the supervisor; retrying the same apply returns the original
receipt without extending its expiry or reviving a revoked decision. After an
ambiguous transport failure, retrieve `result` before deciding what to retry.
Errors return stable `error` and `next_action` fields, without private payloads.

The private `authorizations/conformance-waivers` ledger retains up to 32 previews
per Session and refuses overflow without truncating history. Inspection and
result retrieval work after disconnection and Session termination and never
write or renew authority. `active` means only an unrevoked, unexpired broker
decision for a nonterminal Session, not proof that the supervisor can use it.

The enforcing supervisor checks the exact current condition independently,
invalidates older in-flight checks and suspends authority on decision changes.
Only a fresh source check under the current decision can produce waived isolation
posture. Approval never resumes work; explicit Resume and its normal gates are
still required. Expiry is checked when delivering check results as well as when
starting them. A revoked, expired or ended-Session exception grants nothing.

For an initial launch, the trusted controller first records its ordinary pending
interactive launch authorization. Before consuming it, prepare the exact canonical
newline-terminated launch request:

```sh
sudo /usr/local/lib/louiselm/current/bin/louiselm-launch prepare < launch.json
louiselm-control waiver plan SESSION --json < proposal.json
louiselm-control waiver apply SESSION PLAN_DIGEST --json
```

Preparation measures protected host state and retains a minimal root-owned
observation under the launcher state directory. It consumes no authorization,
acquires no Session identity and starts no Agent. The existing operator commands
use that observation while the launch is pending. The preview binds its exact
request, installed policy, boot, condition and observation time; operator input
cannot supply trusted evidence. Preparation is usable for five minutes and cannot
extend the controller's original authorization expiry. If either expires, obtain
fresh preparation or authorization as appropriate and review again.

Approval is durable but does not start the launch. The controller explicitly
launches the same request; the broker consumes its authorization and the current
waiver decision atomically with respect to approval/revocation. The supervisor
rechecks policy, boot, freshness and actual host conformance before admission.
Changed conditions, broken controls and unreadable failure history still refuse.
Once admitted, the original waiver expiry governs its lifetime; the preparation's
five-minute review window does not shorten a running Session's approved waiver.
Pre-cutover Sessions have no measured failure to waive. Installing the new fixed
`prepare` command and desktop activation remain explicit operator work.

## Run authorization

The operator approves one closed `louiselm.broker.run-envelope/2` document before
the first Session. It fixes the Run ID and envelope revision, exact Beads scope,
Provider policy and shared request total, one verification-plan digest, optional
exact command scope, Session count, and expiry. The broker persists the envelope
and returns its digest. The controller later submits each single-use Session
`GrantRequest` with that digest; the broker checks it as a subset and returns a
distinct launch-request digest. A new envelope revision is refused after any
Session in that Run has been authorized, so active authority cannot change under
a Session. Missing or stale envelopes refuse child launches and verification.
Cold-resume reconstruction also consumes a Session slot and must remain inside
the current Run approval; it cannot derive a replacement from an old Session
to bypass the envelope.

`bead_scope: null` and `provider_requests: null` explicitly deny those families;
omitted fields also deserialize as denied, never as a default grant. Persisted
canonical envelopes always include both fields. No dummy project, Provider,
Model, effect or positive budget is needed. A child carrying a grant for a
denied family refuses before authorization is stored. Allowed families retain
all scope, disclosure, shared-budget and original-expiry checks. `commands` is
independent: a no-Provider/no-Beads Run can allow one exact command with a fixed
timeout and finite uses while refusing delegation. Existing Bead-operator and
qualification workflows still require the positive families they actually use;
they refuse a denied selection instead of inventing permissions.

The installed operator entrypoint accepts a bounded JSON request on stdin and
returns a typed JSON receipt on stdout:

```sh
louiselm-control run authorize --json
```

The request is `{"kind":"run","envelope":{...}}` for operator approval or
`{"kind":"session","grant":{...},"expected_envelope_digest":"..."}` for
a child launch. The socket authenticates the operator UID before reading either
request; an Agent cannot authorize itself. Lua may invoke the CLI asynchronously
through `vim.system()` and retain both returned digests. Verification still uses
its separate request, bound to a consumed Session launch and receipt head; the
installed broker checks its staged plan against the Run envelope before the
operation starts. The first Run path denies child dependency and skill-request
grants, since they have no Run-level ceiling in this contract.

The opt-in installed verification VM gate now uses a separate fixed-plan Run
for each adverse plan. Each Run authorizes exactly two child Sessions (producer
and verifier); it rejects stale identity/revision, widened scopes, a changed
plan, expired/replayed grants and a third Session. The Provider ledger's
separate Run-scoped tests cover refusal of a cap reset across Session IDs.

## Provider budget holds and extensions

When a Run spends its last brokered Provider request, or its Provider
permission expires, the broker records a durable Run-wide hold. Every Session of
that Run is refused further requests and is Parked on its worker's next 1 s tick.
One `run_parked` Attention item names the Run. While the hold stands, Resume is
refused and is not offered in status. Nothing lifts a hold automatically.

The Session's controller lifts it from the installed operator socket:

```sh
louiselm-control provider-extend SESSION REQUEST_ID REQUESTS [EXPIRES_AT_MS] --json
```

`REQUESTS` adds units to the Run's shared total. `EXPIRES_AT_MS` optionally moves
the Provider permission's exclusive expiry later. It must be in the future and
never past the launch's own expiry; a later expiry needs a new launch. Only
interactive Sessions can be extended. The extension must leave a unit unspent and
an expiry in the future, or nothing is recorded (`insufficient`).
`REQUEST_ID` is a retry identity: repeating the same request returns the recorded
extension, and reusing it with other values is a `conflict`. Extensions are
append-only under `provider-requests/extensions/`. Each one lifts exactly one hold
and clears its Attention item.

An extension never resumes work. Resume the Session explicitly afterwards; a
later exhaustion or expiry records a new hold that needs a new extension. Spent
units, including requests whose outcome is unknown, are never refunded.

## Verification

`skills-core/tests/operator.rs` covers UID refusal before lookup, malformed and
oversized frames, slow-peer deadlines, stale socket recovery and foreign/live
path preservation. `tests/control_binary.rs` asserts typed CLI errors and empty
stdout on refusal; the control binary's queue tests reject expired inspection
work and preserve the original exchange deadline. `tests/launch_transport.rs`
checks that idle readiness timeouts neither consume packets nor close channels.
The installed-daemon VM gate executes the actual CLI, compares its canonical
bytes with Agent self-status, checks foreign-Session redaction and distinct
errors, and inspects again after retained-supervisor reattachment. The real
systemd gate checks both runtime directories without conflating their lifetimes.

`skills-core/tests/broker/lifecycle.rs` covers authorization, coordinator scope,
CAS races, restart/replay, refusals, signed-outcome binding and socket-level
quarantine ordering. It also covers status composition: caller-scoped allowed
actions across state, quarantine, expiry and non-descendant targets, and the
composed `SessionStatus` round-tripping through `parse_canonical`. `skills-core/tests/broker/attention.rs` covers outbox
ordering, retry identity, validation and authenticated socket acknowledgements.
`capture-service/tests/attention.rs` covers receiver restart, stale delivery,
gaps/conflicts, capability authentication and the shared wire fixture.

`launch_supervisor/recovery_tests.rs` covers selected bytes, binding/replay,
expiry, corruption, links, interrupted publication and pinned-directory sealing.
The existing `privileged_measured_agent_owns_isolated_tool_lifecycle` VM gate now
also saves/loads the deterministic checkpoint, rejects retention while running,
tests failed sealing, and denies the recycled UID access to old source/retained
data. The ordinary production adapter's unset layout is explicitly refused.
Host-identity fixture executables must be staged in a traversable root-owned
test directory, not below a user's mode-0700 home; do not weaken home permissions
to run this gate.

`tests/broker/recovery.rs` drives controller registration across the real local
transport, including controller/Agent/coordinator refusal, measured-integration
substitution, unavailable ordinary/required admission, pending revalidation,
original-evidence retry, conflicting expiry, restart, expiry and malformed records.
`recovery_dispatch_tests.rs` holds the mechanical callback and proves late
completion cannot revive terminal state. The installed broker VM gate now
initializes the measured checkpoint, proves pre-admission command denial,
registers and retries protected evidence, preserves Park until operator Resume,
executes the approved command after explicit fixture reconnect, and proves cleanup.
These tests support only the synthetic layout described above. The maintainer's
ordinary Lua Session path does not yet construct these installed broker grants;
native vendor support and desktop activation remain the Verified cutover work.

Run both owning crates' complete gates from `docs/agent-testing.md`. These
tests do not establish installed desktop/vendor cutover or a fully Verified
Session; that acceptance remains in `louiselm-d6fv.9`.
