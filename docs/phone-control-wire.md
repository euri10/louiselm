# Phone-control wire contract, version 1

This is the frozen interface for louiselm-qbr.12.29 and its initial consumers
(.30 receiver authority, .31 Neovim controller, .32 Android unlock). It specifies
bytes and boundaries, not an implementation or installed acceptance. The
maintainer-confirmed authority decision is louiselm-nsyrw (superseding
louiselm-qbr.12.23). Capture pairing
alone never grants control; capture transports and verifies phone intent, while
Neovim owns Session policy, state and admission. The desktop account and the
enrolled Android app are trusted; this is not isolation from unrestricted
same-user software or a compromised phone.

## Common rules

All network traffic uses the existing paired-device bearer and receiver-key-pinned
HTTPS. A bearer is necessary but insufficient for protected access. All messages
below are UTF-8 JSON objects, including nested objects. `v` is integer `1`
except for the version-2 Session page, action history responses and local
grant inspection and enrollment approval below; `type` is the exact string shown.
Objects have exactly the listed fields; no duplicates, unknown fields, implicit
defaults, coercions, or trailing values are accepted. The two-key grant encoding
replaces the pre-release one-key encoding; no one-key grants or frames are
accepted, and the signed transcript bytes retain version 1. Null is accepted only for
fields explicitly specified as nullable. Unknown versions, message types, action values or enum
values yield `unsupported`; unknown fields and invalid encodings yield
`malformed`. Do not ignore unknown signed fields. Apart from this clean break,
adding fields or changing semantics requires a new version; no JSON
reserialization is signed.

Unless another bound is stated, a JSON body or socket line is at most 262,144
bytes including the newline on a socket, a string at most 8,192 UTF-8 bytes,
and an array at most 50 elements. Check bounds while reading, before allocation
or state changes. Strings must be valid Unicode, without embedded NULs. JSON
integers are nonnegative and at most 9,007,199,254,740,991 (2^53-1); no
fractional or exponent notation. `hexN` means exactly N bytes rendered as
2N lowercase hexadecimal characters, without separators. Identifiers below
are opaque random 16-byte values (`hex16`), generated with a CSPRNG, never
reused within their authority lifetime; they are not caller-selected paths,
local `session-N` values, or necessarily UUIDs. SHA-256 digests are `hex32`.

Public keys are ECDSA P-256 SEC1 uncompressed points: exactly 65 bytes, first
byte `04`, followed by 32-byte big-endian X and Y. Validate the curve and point.
`receiver_identity` is the SHA-256 of the already pinned receiver's DER
SubjectPublicKeyInfo, not of its certificate. The enrolled-key hash is SHA-256
of its exact 65-byte SEC1 point. Android may use SPKI/PKCS#8 internally; neither
private key is transmitted. Both enrolled private keys are non-exportable. The act key requires a strong
biometric or device credential per signing operation; the read key requires only
an unlocked Android device. Temporary working private keys exist only in
app-process memory. No biometric/PIN value is transmitted.

Signatures use ECDSA P-256 with SHA-256 over the exact byte transcript described
below and are **ASN.1 DER** `SEQUENCE(INTEGER r, INTEGER s)`, encoded as
lowercase hex, at most 72 bytes. Require a single minimally encoded DER value,
valid positive scalars and no trailing bytes; do not accept 64-byte IEEE P1363
raw signatures. Either valid ECDSA S value is accepted; replay identity is the
signed challenge/operation ID, never signature bytes. Use platform JCA
`SHA256withECDSA` and `aws-lc-rs` `ECDSA_P256_SHA256_ASN1`, not a new primitive.

Every signed transcript starts with ASCII `louiselm-phone-control`, one zero
byte, version byte `01`, and a one-byte message kind. Other fields follow in
the exact listed order, without separators or field names. Hex fields decode to
their fixed bytes. Integers marked `u64` are exactly eight big-endian bytes;
although the encoding is unsigned, their accepted range is the JSON range
above. One-byte fields are exactly one byte. No optional fields or trailing
bytes exist in a transcript.

## Enrollment and unlock over HTTPS

The computer's authenticated local operator starts one pending enrollment for
an already paired device, with a fresh enrollment ID, a CSPRNG-generated
eight-decimal-digit matching code (leading zeroes retained), and a 120-second
monotonic expiry. Only one offer is active per paired device; replacing,
expiring or cancelling it invalidates the previous offer. The bearer identifies
the device; a caller-provided device ID cannot select another device. Limit
failed attempts per offer to five, then invalidate it. Display the code on both
devices and require the operator to compare it and explicitly approve the exact
two distinct keys, projects, configured Agents and four independent groups on the computer.
No offer, submission, notification, or successful comparison is approval.

All six HTTPS endpoints use POST with these exact request/response objects.
Errors use the outcome object below. `expires_at_ms` is an informational Unix
millisecond timestamp; the computer enforces expiry using its monotonic clock.

| Path | Request | Successful response |
| --- | --- | --- |
| `/v1/phone-control/enrollment/offer` | `{v,type:"enrollment_offer"}` | `{v,type:"enrollment_offer",enrollment_id:hex16,matching_code:string,receiver_identity:hex32,expires_at_ms:integer}` |
| `/v1/phone-control/enrollment/submit` | `{v,type:"enrollment_submit",enrollment_id:hex16,matching_code:string,enrolled_key:hex65,read_key:hex65}` | `{v,type:"enrollment_pending",enrollment_id:hex16}` |
| `/v1/phone-control/enrollment/status` | `{v,type:"enrollment_status",enrollment_id:hex16}` | `{v,type:"enrollment_granted",enrollment_id:hex16,grant_id:hex16,grant_revision:integer,enrolled_key_hash:hex32,read_key_hash:hex32,receiver_identity:hex32}` or `{v,type:"enrollment_pending",enrollment_id:hex16}` |
| `/v1/phone-control/challenge` | `{v,type:"challenge",grant_id:hex16,grant_revision:integer}` | `{v,type:"challenge",grant_id:hex16,grant_revision:integer,receiver_identity:hex32,challenge_id:hex16,challenge:hex32,expires_at_ms:integer}` |
| `/v1/phone-control/unlock` | `{v,type:"unlock",proof:Proof}` | `{v,type:"unlocked",grant_id:hex16,grant_revision:integer,period_id:hex16,idle_expires_at_ms:integer,absolute_expires_at_ms:integer,send_supported:boolean}` |
| `/v1/phone-control/end` | `{v,type:"end",grant_id:hex16,grant_revision:integer,period_id:hex16}` | `{v,type:"ended",period_id:hex16}` |

The paired receiver advertises Send availability on the authenticated unlock
response for that authority period. Read-key proofs always return `false`.
`true` requires an act-key proof and the current Operate Sessions
grant, healthy bound evidence stores and a live registered write-capable
controller. A missing value means availability is unknown; the phone refuses a
new Send before reserving an identity. The signal is a snapshot, not action
authority; each Send rechecks the grant, storage, controller and native gate.
If an Act replacement cuts an unsettled native gate, the receiver waits briefly
for fresh automatic registration before responding. A timeout reports `false`.
Idle write registrations retain their exact identity; a cut registration is not
silently rebound to a new controller/subject.

The approved grant is persisted with a nonzero revision and the exact enrolled
act (`enrolled_key`) and read (`read_key`) keys and scope. A valid one-key
record has no authority after upgrade; its revision counter is retained and a new
enrollment is required, not scope migration. Scope has four independent groups: `read`, `operate_sessions`,
`control_runs`, `saved_results`. Approved project roots and configured Agent
names are chosen locally; no phone-supplied cwd, executable, environment or
role is a scope grant. A revision change invalidates old proofs and periods.
Re-enabling requires fresh local approval. Disable workspace keeps capture;
Forget phone revokes both.

If the persisted grant structure or a sealed base scope cannot be validated,
phone-control authority is unavailable for every phone; capture remains usable
and the damaged store is retained unchanged. Forget still revokes pairing,
fencing that phone. Recovery requires an explicit desktop operator action and
fresh enrollment; the receiver never derives or repairs scope from damaged
records.

### Local project administration

These messages use the authenticated desktop-only administration socket and
the existing operator capability. They are not phone endpoints and grant no
Run execution authority. Root and project IDs are private `hex16` identities.

- `{v:1,type:"project_roots",capability:string,after:hex16-or-empty-string}`
  returns `{v:1,type:"project_roots",roots:[{id:hex16,path:string}],next_after:hex16-or-empty-string}`.
  Roots are sorted by ID, at most four per page; the cursor is the last ID
  returned when more remain. Paths are local operator metadata, never phone
  list or push content. A listed root may be historical.
- `{v:1,type:"projects",capability:string,after:hex16-or-empty-string}`
  returns `{v:1,type:"projects",projects:[{id:hex16,path:string,root_ids:[hex16]}],next_after:hex16-or-empty-string}`.
  Projects are sorted by ID, at most four per page; paths and root IDs are
  private local operator metadata. Historical paths are not current identity proof.
- `{v:1,type:"register_project",capability:string,path:string,root_ids:[hex16]}`
  returns `{v:1,type:"project_registered",project_id:hex16}`. The operator
  explicitly selects the project and one or more current roots; each root must
  still be the recorded directory and contain the selected project. This
  records identity relationships only; source/checkout binding and current
  phone authorization remain independent requirements.
- `{v:1,type:"link_project_roots",capability:string,project_id:hex16,root_ids:[hex16]}`
  returns `{v:1,type:"project_roots_linked",project_id:hex16}`. Each selected
  root and the project must still be the recorded current directories, and the
  root must contain the project. This explicit action can make the project's
  historical Runs available under already-approved root scope; it does not add
  an Agent, action permission or source/checkout proof.
- `{v:1,type:"freeze_run_source",capability:string,project_id:hex16,run_id:uuid,snapshot:string,includes:[string]}`
  runs the installed optional source integration against that currently verified
  original project and returns `{v:1,type:"run_source",run_id:uuid,project_id:hex16,source_id:hex16,snapshot_digest:string,base_digest:string,base_commit:string}`.
  The output must be new beneath an owner-controlled parent; selected file paths
  are explicit local inputs and never appear in the reply. The retained record
  attests the owner-observed freeze only, not a reviewed checkout, Run admission,
  registration, or phone authority. A missing integration returns `unsupported`.
  On an uncertain outcome inspect the original operation and output before retrying.
- `{v:1,type:"inspect_run_source",capability:string,run_id:uuid}` returns the
  same `run_source` record, including after the original project disappears. A
  damaged or absent record is unavailable; a retained record is not proof that
  the snapshot files remain present or unchanged.
- `{v:1,type:"prepare_run_checkout",capability:string,run_id:uuid,source_id:hex16,checkout:string}`
  materializes the exact retained source into a new separate checkout and returns
  `{v:1,type:"run_checkout",run_id:uuid,project_id:hex16,source_id:hex16,checkout_id:hex16,snapshot_digest:string,head:string,reviewed:false}`.
  The output is a new owner-controlled directory on branch `run/UUID`; the
  integration rechecks the complete source inventory. Creation is not review,
  publication, admission, or permission. Stale source IDs and duplicate outcomes
  refuse; inspect the original outcome before retrying an uncertain request.
- `{v:1,type:"inspect_run_checkout",capability:string,run_id:uuid}` returns the
  retained `run_checkout` record, not a claim that its checkout remains current
  or reviewed. Neither request is a phone endpoint.
- `{v:1,type:"publish_prepared",capability:string,run_id:uuid,source_id:hex16,checkout_id:hex16,selection:string,registration_id:hex16-or-empty-string,expected_revision:integer}`
  explicitly publishes one reviewed, owner-private selection. A new item uses an
  empty registration ID and revision zero; republication names the exact ID and
  current nonzero revision. Success is
  `{v:1,type:"prepared_registered",registration_id:hex16,run_id:uuid,revision:integer}`.
  The owner rechecks the retained source and clean checkout, snapshots the exact
  private file, and checks that the Run UUID has not already been admitted.
  Publication does not reserve that UUID, Start a Run, approve a capability or
  make the snapshot phone-readable by itself.
- `{v:1,type:"list_prepared",capability:string}` returns
  `{v:1,type:"prepared_list",items:[{id:hex16,run_id:uuid,revision:integer}]}`.
  This local-only listing is bounded to 50 items and contains no instructions or
  paths. It is not a phone authorization decision.
- `{v:1,type:"inspect_prepared",capability:string,registration_id:hex16,revision:integer}`
  returns `{v:1,type:"prepared_inspection",registration_id:hex16,published:boolean,revision:integer,binding:RunBinding,selection:string}`
  for the exact retained revision, including after unpublication. `RunBinding`
  is `{run_id:uuid,project_id:hex16,source_id:hex16,checkout_id:hex16,agents:[string]}`.
  The selection is the private exact UTF-8 snapshot and may contain instructions
  and local paths. This endpoint is desktop-only, not a protected phone detail.
- `{v:1,type:"open_prepared",capability:string,registration_id:hex16,revision:integer}`
  returns `{v:1,type:"prepared_waiting",registration_id:hex16,revision:integer,binding:RunBinding,selection:string}`
  only for the current published revision with an unused Run identity and its
  retained source/checkout chain. This private desktop response permits the
  operator to construct a waiting controller; it does not start a Run, register
  a live controller, approve access, or guarantee the checkout is still clean.
  Any later Start must independently recheck the selection and native authority.
- `{v:1,type:"admit_prepared",capability:string,registration_id:hex16,revision:integer,selection_sha256:hex32,generated_work_max:integer,park_ttl_ms:integer}`
  returns `{v:1,type:"prepared_admitted",registration_id:hex16,revision:integer,run_id:uuid,token:string}`
  only for the exact current publication and selection bytes after rechecking
  the source and clean checkout and matching accounting limits. It durably binds that unused Run UUID to the
  original project, source, checkout and configured Agent before attachment,
  while serialized with unpublication. The local-only token is sensitive. This
  records generated-work accounting, not broker approval, execution, a Session,
  a phone grant, or a replacement for the native rehearsal and Start checks.
  An uncertain reply requires inspecting the original Run, never a fresh retry.
- `{v:1,type:"unpublish_prepared",capability:string,registration_id:hex16,expected_revision:integer}`
  returns `{v:1,type:"prepared_unpublished",registration_id:hex16,revision:integer}`
  only for the current published revision. It retains all private revisions and
  does not cancel an admitted Run. These owner operations require Run support;
  publishing, listing, inspection, opening and admission also return `unsupported` if the optional
  skills integration is absent. None opens a controller or changes an Attention.
- `{v:1,type:"register_root",capability:string,path:string}` returns
  `{v:1,type:"root_registered",root_id:hex16}`. This explicitly records a
  fresh local root identity without granting any phone access.
- `{v:2,type:"inspect_grant",capability:string,device_id:string}` returns
  `{v:2,type:"grant_inspection",device_id:string,grant_id:hex16,grant_revision:integer,enrolled_key:hex65,read_key:hex65,receiver_identity:hex32,scope:Scope,scope_digest:hex32,scope_approved:boolean,project_confirmations_valid:boolean}`.
  The scope of a legacy path-only grant without explicit base-scope approval is
  unverified, even when an older project confirmation sealed it. The digest
  identifies the current candidate for review; it does not prove its history.
  `scope_approved=false` prevents challenges and protected access while keeping
  the grant and capture pairing. Damaged individual project confirmations do
  not disable an otherwise approved Session scope.
- `{v:1,type:"approve_legacy_scope",capability:string,device_id:string,approval:LegacyScopeApproval}`
  returns `{v:1,type:"legacy_scope_approved",device_id:string,scope:Scope,project_confirmations_valid:boolean}`.
  `LegacyScopeApproval` is exactly `{grant_id:hex16,grant_revision:integer,scope_digest:hex32,enrolled_key:hex65,scope:Scope}`.
  The desktop operator explicitly selects the complete new project, Agent and
  group lists, including any empty list, and approves the displayed enrolled
  key. The candidate ID, revision, digest, key, receiver identity and pairing
  must still match. Projects resolve to current canonical directories; the
  returned scope is what was approved. Existing verified project confirmations
  remain separately bound to the new scope. Invalid confirmations stay
  unavailable and are reported as such. This operation does not re-pair or
  change the grant ID/revision; it invalidates pending challenges and both
  read and Act periods. Already-approved or non-legacy grants reject this
  operation.
  On an uncertain reply, inspect the grant before trying again.
- `{v:1,type:"confirm_legacy_project",capability:string,device_id:string,grant_id:hex16,grant_revision:integer,scope_digest:hex32,project_id:hex16}`
  returns `{v:1,type:"legacy_project_confirmed",device_id:string,project_id:hex16}`.
  It confirms one retained project for this exact legacy path-only grant after
  its base scope is approved. A changed grant, revision or scope
  refuses the confirmation; a currently paired device and Read group are
  required. A retained project-to-root relationship may be used after the
  original project directory disappears, but a matching root must still be the
  recorded current directory. Confirmation does not re-pair or grant an action.
- `{v:1,type:"recover_legacy_project",capability:string,device_id:string,grant_id:hex16,grant_revision:integer,scope_digest:hex32,project_id:hex16}`
  returns `{v:1,type:"legacy_project_recovered",device_id:string,project_id:hex16}`.
  The authenticated desktop operator explicitly discards a damaged legacy
  confirmation list and selects exactly this project within the intact approved
  base scope. The same pairing, grant, revision, receiver, Read-group and
  current project-root checks apply. An intact confirmation list rejects
  recovery; ordinary confirmation adds further projects. Before rewriting a
  store with damaged confirmations, preserve its original bytes privately.
  The snapshot is never authority. Neither operation changes the base scope.
- Local enrollment approval is version 2:
  `{v:2,type:"approve",capability:string,device_id:string,enrollment_id:hex16,enrolled_key:hex65,read_key:hex65,scope:Scope,project_root_ids:[hex16]}`.
  `Scope` is exactly `{projects:[string],agents:[string],groups:[string]}`.
  Empty `project_root_ids` creates a fresh identity for each selected project
  root. Otherwise it has one existing root ID per project in the same order;
  each recorded root must still match the selected directory. Success is
  `{v:2,type:"enrollment_approved",device_id:string,grant_id:hex16,grant_revision:integer,project_root_ids:[hex16]}`.
  Local errors use the version-1 closed error object below. Legacy path-only
  grants do not gain Run scope by being loaded or matched by path.

A challenge is 32 fresh random bytes plus a fresh challenge ID, bound to the
paired device, grant revision and receiver identity; it expires after 120
seconds, is single-use, and a newer challenge replaces the outstanding one for
that grant. Only the computer may issue or consume it. A proof succeeds only
against that live, unconsumed challenge and current grant, atomically consuming
the challenge. Invalid proofs must not start a period. Disconnection or loss
of challenge state fails closed. New periods get a fresh random period ID.

`Proof` has exactly `grant_id:hex16`, `grant_revision:integer`,
`enrolled_key_hash:hex32`, `receiver_identity:hex32`, `challenge_id:hex16`,
`challenge:hex32`, `working_key:hex65`, and `signature:hex` (DER as above).
The enrolled key selected by its signed hash signs kind `01` followed by:

```text
grant_id[16] | grant_revision:u64 | enrolled_key_hash[32] |
receiver_identity[32] | challenge_id[16] | challenge[32] | working_key[65]
```

The receiver verifies the proof against the corresponding enrolled key, never
against a phone-supplied role. The read key can open only read authority, requiring
the `read` group and permitting actions 1, 2, 12, 48–50, 52–57 and 80–88. All
other operations require their acting authority; a read proof for a known acting
operation is `out_of_scope` even if the grant has all groups. Read and Act periods
have distinct identifiers and independent leases. Opening/replacing the read
period does not replace the Act period, cut a Send gate or renew acting authority.

The trusted computer enforces five minutes of actual phone-interaction
inactivity and a one-hour absolute period limit. Background polling, output,
sync, failed requests and replay never refresh inactivity. A valid explicit
interaction may refresh only an unexpired period and never the absolute limit;
its idle deadline starts at the interaction, not delayed response delivery.
Both limits include computer suspend. An unavailable or inconsistent Linux
boot clock refuses workspace authority instead of extending it.
Screen-off discards read authority, not an established Act key. Act authority
is process-only on the phone and ends on idle/absolute expiry, app process
restart or explicit Lock actions. Only an admitted real interaction signed
under an Act period renews its idle deadline; read-key traffic cannot renew it.

The end endpoint authenticates the paired device, then checks its exact current
grant, revision and Act period ID. It only relinquishes authority; it cannot sign
or authorize an operation. Under the native generation barrier it cuts every
unsettled gate (registered or dispatched without a validated final owner
result), then removes the Act lease. Old, read-only or foreign period IDs cannot
end a successor. Settled gate IDs remain replay-protected; failed cuts refuse
confirmation. Read authority and idle controller attachments remain independent.
The phone discards its key before requesting end; if delivery is unconfirmed,
the original computer deadlines still bind. A gate that already won is not
rolled back. Recheck revocation, scope and both deadlines before protected
delivery and admission, serialized with their owning state changes.
Already admitted work is not rolled back. The owner verifies the proof and
request; an `unlocked` or `approved` Boolean from the receiver is not authority.

## Signed request and first payload

`POST /v1/phone-control/request` accepts `{v,type:"request",request:Request}`.
`Request` has exactly `grant_id:hex16`, `grant_revision:integer`,
`period_id:hex16`, `receiver_identity:hex32`, `controller_id:hex16`,
`subject_id:hex16`, `action:integer`, `payload:hex`, `payload_hash:hex32`,
`operation_id:hex16`, `expected_revision:integer`, `interaction:integer`, and
`signature:hex`. The working key signs kind `02` followed by:

```text
grant_id[16] | grant_revision:u64 | period_id[16] | receiver_identity[32] |
controller_id[16] | subject_id[16] | action:u8 | payload_hash[32] |
operation_id[16] | expected_revision:u64 | interaction:u8
```

`payload_hash` is SHA-256 of the decoded exact payload bytes and must match
before any protected delivery or effect. `interaction` is `0` for background
and `1` for an actual explicit phone interaction, not a poll or callback. It is
signed but does not independently establish current authority. `operation_id`
is fresh per logical request and is reserved before admission: a second use is
replay, including a differently signed request. Write-operation identities and
their replay protection persist before forwarding. The operation ID is also the
request/response correlation ID.

Version 1 defines action `1`, `read_session`, requiring the `read` group.
Its payload is exactly `before:u64 | limit:u16`, both unsigned big-endian:
`before=0` requests the newest page; otherwise it is an exclusive sequence
cursor returned by the same live subject. Limit is 1–50. The owner returns entries
in ascending sequence order. `expected_revision=0` asks for current state;
otherwise it must equal the current subject revision. The controller and
subject IDs identify one exact live controller and Session incarnation, not a
reusable ACP or local Session ID. A lost/restarted controller, disposed subject,
reused local ID, wrong controller, or mismatched nonzero revision cannot select
a replacement. Other actions need a defined versioned schema before use.

Action `3`, `send_prompt` version 1, requires `operate_sessions`. Its payload
is exactly `01 | text:utf8`: one version byte followed by 1–4095 bytes of valid
UTF-8 without NUL. The phone explicitly sends the reviewed text; no desktop
draft, staged context or skill selection is implied. `interaction` must be `1`,
`expected_revision` must be nonzero, and the controller and subject must be
nonzero exact incarnations. The owner rechecks that revision, current authority
and Session readiness before admission. The signed request and payload digest
bind the entire action; accepting this schema alone grants no authority or
indicates that a Send was admitted, dispatched or completed.

After recording the native owner's proven result, success uses the existing
`{v:2,type:"action_history",request_id:hex16,record:ActionRecord}` response.
Both `request_id` and `record.operation_id` are the original Send operation ID.
An `accepted` result is not a completed turn. A missing or invalid owner reply,
or a failed archive write, leaves the action unknown; it never permits an
automatic resend. Signed action-2 history reconciles later durable owner phases.
Before reserving another prompt, the receiver also refreshes nonterminal owner
evidence. An unknown dependent operation remains a blocker until a terminal
owner report or a native proof of independence. A distinct Send may join the
Session queue while an earlier prompt is accepted or dispatched; acceptance
alone does not prove the turn finished.

Action `4`, `answer_question` version 1, requires `operate_sessions`. Its
payload is exactly `01 | question_seq:u64 | option_index:u8`, with integers in
big-endian order. `question_seq` is the positive history sequence of a current
question, at most 2^53-1; `option_index` is one-based in the displayed options
array, from 1 to 50. `interaction` must be `1`, `expected_revision` must be the
nonzero displayed page revision, and controller and subject must identify the
exact live incarnations. The owner checks the same complete, current,
single-choice question and offered option at the original response transition.
An ACP request ID alone is not a question identity.

For a complete current plan review, version 2 is `02 | sequence:u64 |
response_json:utf8`, bounded to 4096 bytes in total. The JSON object carries an
explicit `outcome` of `approved`, `cancelled`, or `abandoned`; only `cancelled`
may include `feedback`. The owner verifies the signed bytes, exact displayed
plan and revision, and validates the result against the original ACP request
before consuming the one-use admission gate. Missing or truncated plans remain
read-only. Feedback and plan text are not written to the action journal.

For a complete current question set, version 2 uses the sequence of its first
question and an object with `outcome` and, except for `cancelled`, `selections`.
The selections array follows the displayed question order and contains one
`{options:[index,...],notes?:string}` per question. Indices are one-based,
unique and in offered order. Notes without a selected option mean freeform
`Other`. `accepted` sends the reconstructed answers and exact offered previews;
`chat_about_this` and `skip_interview` are available only in plan mode and use
the responder's partial-answer shape. The original Session validates the whole
result, and the action journal retains only its digest, never the answer text.

The owner durably records `accepted` only after the local transport accepts the
response write. That write is asynchronous and proves neither Agent receipt nor
completion. A failed or uncertain write,
missing owner evidence or lost reply remains unknown until the original
operation's evidence can be read with a fresh signed action-2 Read request.
Neither reconciliation nor reopening resends an Answer. A no-effect outcome
requires the native owner to exclude a later delivery and record its fence.
An accepted, still-running Send can own the question being answered; an unknown
prior operation still blocks dependent actions. The shared test-only
[Answer vector](../android/app/src/test/resources/phone-control-answer-v1.json)
uses the working test key from the existing fixture.

Actions `5`–`8`, `queue_cancel`, `queue_move`, `queue_replace` and
`queue_continue`, require `operate_sessions` and manage the exact shared queue
of the selected live Session. Their payloads are respectively `01 | entry_id`,
`01 | entry_id | position:u16`, `01 | entry_id | replacement:utf8`, and `01`;
entry IDs are opaque `hex16` values, positions are one-based, and replacement
text is 1–4095 bytes of valid UTF-8 without NUL. `interaction` is `1` and
`expected_revision` must equal the displayed nonzero Session-page revision.
Queue writes are admitted only at the current revision, increment that
revision on success, and return `{v:1,type:"queue_result",controller_id,
subject_id,operation_id}`. A stale revision or missing entry is a no-op
refusal; retrying requires a fresh page. A Send received while the Session is
busy is admitted to this queue by default, while Answer retains its question
transition semantics.

Phone-authored waiting entries retain their original grant identity with the
computer-side queue. Before dispatch, the native owner obtains a one-use gate
from the receiver's owner-only administration socket. The receiver checks that
the same enrollment and scope still exist; it does not require or renew a read
or Act period. Disable or Forget cuts the gate, and unavailable or
invalid authority leaves the entry paused for review. The gate is consumed at
the native ACP transport boundary; neither client silently skips that entry.

Action `9`, `stop_turn`, requires `operate_sessions` and carries
`01 | turn_id:hex16` for the exact displayed turn. Its signed nonzero page
revision and one-use gate bind the current controller, Session, authority and
target. The owner journals acceptance only after requesting Stop; acceptance is
not Agent acknowledgement. The shared queue remains paused and retains waiting
instructions. Lost or uncertain outcomes are reconciled without replay.

Action `10`, `stop_and_send`, carries `01 | turn_id[16] | text:utf8` and
`interaction=1`. The text is the explicitly reviewed frozen submission, at
most 4079 bytes without NUL. The owner durably reserves it outside the 20
ordinary waiting places before requesting cancellation. Acceptance confirms
reservation, not cancellation or delivery. The original action's completed
evidence records acknowledgement of cancellation for that exact target;
normal completion, an unsent request, and unknown outcomes do not. After the target's actual
cancellation acknowledgement, action `11`, `dispatch_replacement`, carries
`01 | turn_id[16] | entry_id[16] | original_operation_id[16]` with
`interaction=0`, so the automatic second step cannot renew the Act period.
The owner matches all three identities and the original grant, Act period,
receiver, controller and Session; a fresh one-use gate is consumed at the
replacement's transport boundary. A lost reply is reconciled, never replayed.
The second action reports dispatched only after the replacement reaches that
boundary; this does not claim that the Agent completed it.
Action history retains the reviewed target turn with action `10`; action `11`
also retains the reservation entry and original operation IDs. These opaque
identifiers contain no instruction text, remain after the queue entry settles,
and the dispatch linkage must match the signed payload digest.
Older waiting entries stay paused and a Stop can veto the replacement before
dispatch. Both actions require `operate_sessions` and a current page revision.

Action `12`, `read_settings`, requires `read` and carries `01`, a nonzero
Session-page revision and the exact controller and subject. The owner returns
the choices only while that Session is idle and the revision still matches.
The closed response is `{v:1,type:"session_settings",controller_id:hex16,
subject_id:hex16,operation_id:hex16,revision:integer,options:[SettingChoice],
turn?:{id:hex16,settings:Settings}}`. If a turn has reached the ACP dispatch
boundary, `turn` describes the most recent dispatched turn and the exact
advertisement retained at that boundary, even if current settings later change.
The turn ID is nonzero. While the Session is busy, `options` is empty.
Each choice is `{category:string,name:string,choices:[string],selected:integer}`.
Categories are ordered `model`, `thought_level`, `mode`, with at most one per
category. Labels are nonempty, unique within an option, at most 256 UTF-8 bytes
and contain no ASCII controls; each option has 1–50 choices and a one-based
selected index. Unavailable or ambiguous advertisements are omitted.

Action `13`, `set_setting`, requires both `read` and `operate_sessions` and
the same exact Session and nonzero revision. Its payload is `01 | option:u8 |
choice:u8`, where both one-based indices refer to the displayed ordered choices.
The phone must explicitly select a different value. Neovim rechecks the full
advertisement, revision, owner and current one-use authority immediately before
the ACP write. Apply one option at a time; reread the Agent's choices after a
Model change before selecting dependent effort. Acceptance means the local ACP
write was attempted, not that the Agent confirmed the value. Completion requires
the matching acknowledgement and a durable option observation linking its
request and effective tuple. Unknown or still-pending changes block dependent
actions until reconciled; a new attempt requires owner proof of no effect and a
fence followed by a fresh review. Access mode remains an Agent option, never a
LouiseLM permission or Run authorization.

Action `48`, `list_controllers`, requires `read`. Its signed controller and
subject IDs are all-zero 16-byte values: this receiver-wide discovery request
has no Session target. The payload is `after_controller_id[16] | limit:u8`;
the all-zero cursor starts at the first page and limit is 1–50.
`expected_revision` is zero. Success is the closed object
`{v,type:"controller_list",operation_id:hex16,controllers:[hex16],next_after:hex16-or-empty-string}`.
The opaque IDs identify currently attached controllers, sorted ascending;
`next_after` is the last returned ID only when another remains. They reveal no
Session metadata or authority. A subsequent list request is signed for the
exact controller. No attached controllers means `unavailable`.

Action `49`, `list_sessions`, requires `read`. The signed controller ID is
the exact attached incarnation and the subject ID is all zeroes. The payload
is `after_subject_id[16] | limit:u8`; the all-zero cursor starts at the first
page and limit is 1–50. `expected_revision` is zero. The controller verifies
the original phone proof and lists only live Sessions in the approved project
and Agent scope, using its actual registries. Success is the closed object
`{v,type:"session_list",controller_id:hex16,operation_id:hex16,sessions:[SessionSummary],next_after:hex16-or-empty-string}`.
Each `SessionSummary` is exactly `{subject_id:hex16,name:string,agent:string,
project:string,status:string,truncated:boolean}`. Name, Agent and canonical
working directory labels are each bounded to 512 UTF-8 bytes; shortening is
indicated by `truncated`. Status uses the `session_page` values except
`disposed`. Subjects are sorted ascending; `next_after` is the final returned
subject only when another authorized Session remains. Refresh from the first
page to discover new Sessions. A row's controller and subject IDs are an exact
navigation target, not a reusable registry-local ID. A missing or replaced
controller and a disposed Session cannot select a replacement. The receiver
rechecks pairing, grant, period and controller before protected delivery.

Action `50`, `list_selection`, requires `read`. The signed controller ID is
one exact attached incarnation and the subject ID is all zeroes. Its payload is
`after_project_id[16] | limit:u8`, with an all-zero first cursor and a limit of
1–50; `expected_revision` is zero. The controller verifies the phone proof and
returns only currently configured Agent names also present in the grant, without
consulting or constructing Sessions. The receiver combines this with current
owner-registered project identities inside the approved roots (or an exact
confirmed legacy project). Replaced or missing directories are excluded.
Success is the closed object
`{v:1,type:"selection_list",controller_id:hex16,operation_id:hex16,agents:[string],projects:[{id:hex16,path:string}],next_after:hex16-or-empty-string,operate_sessions:boolean}`.
Agent names and project paths are each at most 512 UTF-8 bytes. Projects are
sorted by identity and `next_after` is the last returned identity only if a
further authorized project exists. The Agent list is bounded by the 50-entry
grant. `operate_sessions` reports whether the current grant includes
`operate_sessions`; it conveys no construction authority. Pairing, grant,
read or Act period and exact controller are rechecked before delivery. This read
does not start an Agent, create a Session or send an instruction.

For these discovery actions, `interaction` may be one only for an explicit
phone action; automatic page continuation and background reads use zero.

Action `51`, `create_session` version 1, requires `operate_sessions`. The
signed controller and a fresh, nonzero phone-generated subject identify the
new Session incarnation; `expected_revision` is zero and `interaction` must
be one. The signed binary payload is `01 | project_id[16] | agent_utf8`.
The project ID and Agent come from action 50; the payload contains no path.
The receiver resolves the exact retained project identity, checks the current
grant and Agent, and rechecks them at the one-use admission gate. Neovim owns
the registry and launches the configured Agent in that project without sending
a prompt. The chosen Agent remains bound to the Session.

The phone, receiver and Neovim reserve the operation before creation. A
successful admission returns the usual `action_history` with the original
controller, subject, operation and payload hash; `completed` records successful
startup. After a lost reply the phone queries that original identity and never
resends automatically. An unresolved creation blocks another creation for the
same project and Agent until durable evidence resolves it; an explicitly
reviewed `fenced_no_effect` permits a fresh selection and attempt.

Action `81`, `voice_history`, requires `read`. Both signed subject fields and
`expected_revision` are zero. The payload is `has_cursor:u8 | uuid[16] |
limit:u8`: a zero marker requires zero UUID bytes and starts the list; a one
marker uses the exact exclusive UUID, including the all-zero UUID. Limit is
1–50, with at most 20 rows returned per page to bound JSON escaping. The closed reply is `{v:1,type:"voice_history",operation_id:hex16,
records:[{id:uuid,controller:hex16,subject:hex16,project:string,agent:string,
has_result:boolean,state:string,failure:string}],next_after:uuid-or-empty-string}`. State is
`pending`, `running`, `retrying`, `completed`, `failed`, or `cancelled`. Rows and cursor are
filtered before delivery by the current receiver, Read grant, approved project
roots and Agent scope. IDs retain the original Session incarnation; an ended
controller need not reconnect. A cursor never conveys authority.
`failure` is the bounded, sanitized provider error for a failed or retrying job,
and is empty for all other states.

Action `82`, `voice_result`, requires `read` and the exact nonzero original
controller and subject. Its payload is `recording_uuid[16] | offset:u32`, and
`expected_revision` is zero. The closed reply is `{v:1,type:"voice_result",
operation_id:hex16,id:uuid,receiver:hex32,controller:hex16,subject:hex16,
project:string,agent:string,draft:hex32,revision:hex32,offset:integer,
next_offset:integer,total_bytes:integer,text:string}`. `total_bytes` is the
complete original's UTF-8 byte length. `text` contains at most 32 KiB of UTF-8
without splitting a character; offsets count UTF-8 bytes and zero `next_offset`
means complete. Every page is independently signed and checked against the
current grant and pairing. The association identifies an original recording and
draft revision, not permission to write or send. Neither read starts a job or
submits a Session prompt.

Actions `83`–`85` are capture-owned voice jobs and require `read`,
the current pairing, a signed read or Act period, approved project/Agent scope, and
the exact original controller and subject. They never admit a Session prompt.
An action reply is `{v:1,type:"voice_job",operation_id:hex16,id:uuid,state:string}`;
viewing archived content or job history still separately requires `read`.

Action `83` uploads audio with `PUT /v1/phone-control/voice`, content type
`audio/mp4`, the usual bearer credential and an `X-Louiselm-Voice-Request`
header containing the closed signed `{v:1,type:"request",request:...}` JSON.
Its signed payload is `1:u8 | uuid[16] | sha256[32] | recorded_at_ms:u64 |
duration_ms:u64 | length:u64 | draft_id[32] | draft_revision[32] |
source_digest[32]`; `expected_revision` and `interaction` are zero. The source
digest is SHA-256 of `"louiselm-voice-source\0" | project_length:u16 | project |
agent_length:u16 | agent`, using UTF-8 bytes and big-endian lengths. The owner
provides and rechecks the canonical project and configured Agent; signed source
bytes cannot grant scope. The receiver streams at most 20 MiB, verifies the
signed length and digest, and publishes a job only while the current grant,
read or Act period, pairing and scope still permit admission. Repeating a UUID and
identical association reuses the original job; changing either is refused.

Action `84` cancels the exact retained UUID using payload `uuid[16]`. Action
`85` explicitly starts another bounded retry cycle using `uuid[16] |
retry_id[16]`. The retry ID is durable across uncertain delivery; each signed
transport request uses a fresh operation ID. Both use `expected_revision=0`.
Background retransmission has `interaction=0` and cannot renew authority.
Cancellation fences queued work and retries but cannot roll back an already
in-flight Provider call or remove the retained original and any late result.

Action `52`, `list_prepared`, requires `read`. The controller and subject IDs
are all zeroes; `expected_revision` is zero. Its payload is exactly the
16-byte exclusive registration-ID cursor; zero starts from the beginning.
Success is `{v:1,type:"prepared_page",request_id:hex16,items:[PreparedSummary],next_after:hex16-or-empty-string}`,
where each `PreparedSummary` is `{registration_id:hex16,run_id:uuid,revision:integer,state:"prepared"}`.
Each page contains at most one eligible item and no instructions or paths. A
nonempty page always returns that item's ID as `next_after`; request another
page until an empty page returns an empty cursor. This avoids disclosing whether
other phones' registrations exist. Results are live, ordered by registration ID;
refresh from zero to discover later publications. The owner checks the current
Read grant and complete project/Agent scope for each returned row and holds its
Run and publication locks through final authorization. There is no per-phone
registration list, no live-controller requirement, and no Start or approval.

Action `53`, `read_prepared`, requires `read`. The controller ID is all zeroes,
the subject ID is the exact `hex16` registration ID, the payload is empty, and
`expected_revision` is its nonzero published revision. This owner-backed read
does not require a live controller. Success is
`{v:1,type:"prepared_detail",request_id:hex16,registration_id:hex16,run_id:uuid,revision:integer,detail:PreparedDetail}`.
The closed detail is `{state:"prepared",agent:string,beads:[{id:string,prompt:string}],execution:Execution,max_sessions:integer,verification_plan_digest:string,bead_scope:BeadScope,provider_requests:ProviderScope,skill_requests:SkillScope,skills:Skills,network:string}`.
`Execution` is `{kind:"duration",duration_ms:integer}` or
`{kind:"stop_by",expires_at_ms:integer}`. `BeadScope` is exactly
`{project_digest:string,role:"coordinator",issue_ids:[string],effects:[{kind:"comment_add"}],max_mutations:integer,expires_at_ms:0}`.
`ProviderScope` is `{disclosure_profile:string,provider:string,upstream:string,addresses:[string],models:[string],max_effort:string,max_run_requests:integer,expires_at_ms:0}`.
`SkillScope` is `{enabled:boolean,agents:[string],allow_run:boolean,allow_supply:boolean}`;
disabled scope has an empty Agent list and both flags false. `Skills` is
`{mode:"off",view_digest:string}` or
`{mode:"enabled",generation_digest:string,view_digest:string}`; network is
`denied` or `brokered`. There are three to five reviewed Beads and the complete
private selection is bounded to 65,536 bytes. Prompts are exact and can contain
sensitive text or paths; local cache, journal, checkout and selection-file paths
are not included. The owner rechecks pairing, the current read or Act period and
Read grant, original-project and every contributing Agent scope, exact retained
source/checkout identities, unused Run UUID, and published revision while
serializing against unpublication and admission. Missing integration is
`unsupported`; a stale, unpublished or already-admitted item is refused. A read
does not open a controller, admit a Run, activate its deadline or grant a capability.

Action `54`, `list_runs`, requires `read`. Controller and subject IDs and
`expected_revision` are zero. The 17-byte payload is `00 | zero[16]` for the
first page or `01 | uuid[16]` for an exclusive cursor. Success is
`{v:1,type:"run_page",request_id:hex16,items:[{run_id:uuid,revision:integer,state:string}],next_after:uuid-or-empty-string}`.
At most one authorized row is returned; a nonempty page uses its Run UUID as
the cursor and an empty page ends the scan. Old unbound Runs and foreign scope
are not listed. Discovery refuses rather than truncate when more than 4,096
canonical Run files exist. This is a current durable projection, not proof of
a connected controller, and contains no instructions, Session IDs or paths.

Action `55`, `read_run`, requires `read`. The controller ID is zero, the subject
is the Run UUID's exact 16 bytes, payload is empty, and `expected_revision` is
zero for current state or an exact nonzero revision. Success is
`{v:1,type:"run_detail",request_id:hex16,run:RunDetail}` where `RunDetail` is
`{run_id:uuid,revision:integer,state:string,freshness:"durable_current",controller:"not_checked",has_session:boolean,load_session:string,work:{ceiling:integer,consumed:integer,reserved:integer,remaining:integer},pending_mutations:integer,park_expires_at_ms:integer,park_expired:boolean,resume_pending:boolean,resume_deadline_ms:integer}`.
State is `admitted`, `active`, `parked`, `cold_parked`, `resuming`, or
`disposed`. Park expiry is evaluated against the receiver's clock; it does not
claim cleanup occurred. `load_session` is the Agent-advertised capability, not
a promise of lossless recovery; its values are `unknown`, `supported` and
`unsupported`. The resume deadline is zero unless resumption is pending. The
owner checks the retained source/checkout
chain, current pairing, Read grant, original-project scope, every contributing
Agent and the exact locked Run revision through delivery. Missing integration
is `unsupported`; an unbound, damaged or stale Run is refused. These reads
neither verify a controller nor change Run state, deadline, spending or Attention.

Action `56`, `read_run_live`, requires `read` and uses the same zero controller,
Run UUID subject, empty payload, and durable `expected_revision` as action 55.
Its closed response is
`{v:1,type:"run_live",request_id:hex16,run_id:uuid,durable_revision:integer,controller:string,live:LiveRunView-or-null}`.
`controller` is `connected`, `absent`, or `unreachable`. The receiver probes at
most 50 current controller connections; `absent` means all answered and none
owned this Run, while an incomplete, invalid or ambiguous result is
`unreachable`. A connected `LiveRunView` is
`{controller_id:hex16,owner_id:hex16,status:string,phase:string,bead_index:integer,bead_total:integer,bead_id:string,sessions:[{subject_id:hex16,agent:string,status:string}],sessions_truncated:boolean}`.
It contains at most 50 current Session incarnations, no prompt or ACP ID, and
is an observation made during this request, not cached durable state or a
promise that the controller remains connected. The receiver checks the exact
retained registration and source/checkout binding, all contributing Agents,
current pairing, grant, lease, durable revision and unchanged controller set
before delivery. It confirms the same live owner incarnation on a second probe;
the owner ID changes on replacement or reconnect. A reconnected controller or changed Run requires a fresh read;
an old Session subject must never be resolved to a replacement. This action does
not itself authorize reading the linked Session or change the Run.

Action `57`, `read_run_session`, reads a linked Session under the `read` group.
The signed controller and subject are the exact `controller_id` and Session
`subject_id` from action 56. Its 51-byte payload is version byte `01`, Run UUID
(16 bytes), `owner_id` (16 bytes), exact durable Run revision (unsigned 64-bit
big-endian), exclusive Session-history cursor (unsigned 64-bit big-endian),
and page limit (unsigned 16-bit big-endian, 1–50). The signed
`expected_revision` is the Session projection revision, zero for its current
revision. The response is the same version-2 `session_page` as action 1. The
controller verifies the signed request and checks that this exact current
Session object belongs to the exact admitted Run-owner incarnation, including
after asynchronous history reads. The receiver independently checks current
pairing, Read grant, lease, original-project/source/checkout binding, complete
contributing-Agent set, durable revision and controller before dispatch and
again before delivery; the preflight does not renew the lease. The
worker checkout need not itself be a separately approved project. A stale owner,
Session, Run revision or controller is refused; an old target is never resolved
through an ACP ID. Reading grants no control authority.

Action `80`, `read_saved_review`, requires `read`. The controller is zero and
the subject is the exact Run UUID bytes; `expected_revision` is zero. The
payload is `01 | result_length:u8 | result_id:ascii | revision[32] | file:u32 |
side:u8 | offset:u32`, with big-endian integers. The result ID has 1–128 ASCII
letters, digits, `_` or `-`. Side is 0 for before and 1 for after. File is at
most 10,000 and offset at most 128 MiB. The first request has an all-zero
revision and cursor; continuation uses the preceding page's nonzero revision
and exact next cursor. A page contains at most 4,096 UTF-8 content bytes.

Success is `{v:1,type:"saved_review",request_id:hex16,run_id:uuid,result_id:string,revision:hex32,producer_agent:string,agents:[string],destination:string,base_commit:string,verification_digest:string,plan_digest:string,verifier_inputs_digest:string,result_digest:string,commands_passed:integer,current_verification:string,current_provenance:string,file:ReviewFile-or-null,next:ReviewCursor-or-null}`.
`ReviewFile` is `{path:string,change:string,side:string,offset:integer,text:string,binary:boolean,executable:boolean}`;
change is `added`, `modified` or `deleted`, and side is `before` or `after`.
`ReviewCursor` is `{file:integer,side:string,offset:integer}`. Current
verification is `matching`, `changed`, `quarantined` or `unavailable`; current
provenance is `untainted`, `session_output_tainted` or `unknown`. These are
broker observations, not proof that current tools, rules, destination/base,
or action authority are valid. The nullable file and next fields are the only
nulls in this response.

For a first-page request whose result has since been decided or whose
application has started, success is instead exactly
`{v:1,type:"saved_review",request_id:hex16,run_id:uuid,result_id:string,state:string}`.
The owner-observed state is `accepted`, `discarded`, `application_unknown`, or
`application_completed` (completed application without durable acceptance).
This response contains no file, cursor, verification or other review evidence.
It is an observation at the last refresh, not permission to act or retry.
A continuation using an old revision remains unavailable after a decision or
started application; it cannot return a status for a different revision.

The exact native result owner verifies the Run/result and current revision and
checks its pinned destination's canonical path and device/inode. Delivery also
requires the retained original-project/source/checkout chain, the same retained
checkout identity, the complete current contributing-Agent scope, and current
pairing, Read grant and read or Act period. No live controller or unexpired Run is
required. Missing integration is `unsupported`; missing, changed or corrupt
evidence is explicit. Reads never change Attention or grant saved-result action
authority. Content is protected, bounded and inert, never push or log content.

Actions `86`–`88` operate on a current Attention generation. All require a
fresh signed operation, `interaction=1`, zero controller and subject IDs,
current pairing, grant and read or Act period. The expected revision is the
displayed snapshot generation; any generation change refuses the effect.

Action `86`, `dismiss_stopped_attention`, requires `read`. Its payload is `01 | source_operation_id[16]` for one
turn, or `02` for all eligible turns. Only Session `turn_ready` items with a
matching, valid local stopped record and an approved current project and Agent
are eligible. The receiver rechecks the exact record before clearing. Other
items and unknown Sessions are retained. Success is
`{v:1,type:"attention_dismissed",request_id:hex16,generation:integer,dismissed:integer}`.

Action `87`, `read_recorded_attention`, requires `read` and payload `01`.
It finds at most 50 unambiguous older completed turns, with at most 240,000
serialized result bytes, and delivers only those in current approved project
and Agent scope. The legacy connection identifies the original working-directory
path; it does not prove that directory's historical inode. Success is
`{v:1,type:"attention_recorded_results",request_id:hex16,generation:integer,items:[RecordedAttention]}`,
where each `RecordedAttention` is exactly `{subject_id:uuid,source_operation_id:uuid,connection_id:uuid,agent:string,evidence_digest:hex32,text:string}`.
The digest is SHA-256 of the concatenated binary SHA-256 digests of the exact
Session log and connection log, in that order. This read does not clear a card.

Action `88`, `mark_recorded_attention_seen`, requires `read` and payload
`01 | count:u8 | (subject_id[16] | source_operation_id[16] | connection_id[16] | evidence_digest[32])*count`,
with 1–50 distinct turn keys. The phone sends it only after drawing the
corresponding results. The receiver rechecks scope, generation, both exact logs
and the final answer before clearing all specified cards atomically; changed
or ambiguous evidence is refused. Success is
`{v:1,type:"attention_seen",request_id:hex16,generation:integer,cleared:integer}`.

Action `2`, `read_action_history`, also requires `read`. Its decoded payload is
one of `00 | operation_id[16]` (one record), `01 | limit:u8` (first page), or
`02 | after_operation_id[16] | limit:u8` (next page), with limit 1–50. For one
record, the signed controller and subject IDs identify the original
incarnations, even after their owner disconnects. For pages both IDs are 16 zero
bytes. `expected_revision` and `interaction` must both be zero. The request has
its own fresh operation ID. It is never forwarded to Neovim and renews neither
period. Capture-service checks the current pairing, grant, lease, signature,
replay guard and each retained operation's locally established project and
Agent scope before delivery. A replacement phone with a matching current read
grant may discover and inspect history; a revoked or out-of-scope phone cannot.

One-record success is `{v:2,type:"action_history",request_id:hex16,record:ActionRecord}`.
A page is `{v:2,type:"action_history_page",request_id:hex16,records:[ActionRecord],
next_after:hex16-or-empty-string}`. `request_id` is the lookup's operation ID.
Records are ordered by their original operation IDs; `next_after` is the last
returned ID when another authorized record remains, otherwise the empty string.
Restart at the first page to discover records added before a prior cursor.

`ActionRecord` is the closed object `{operation_id:hex16,receiver_identity:hex32,
controller_id:hex16,subject_id:hex16,action:integer,payload_hash:hex32,
grant_id:hex16,grant_revision:integer,period_id:hex16,expected_revision:integer,
recorded_at_ms:integer,updated_at_ms:integer,state:string,
evidence:hex32-or-empty-string,accepted_evidence:hex32-or-empty-string,
dispatched_evidence:hex32-or-empty-string,completed_evidence:hex32-or-empty-string}`.
Its operation and period IDs are those of the original write, not the current
history read. A phone compares both with its pending identity before using the
outcome.
State is `unknown`, `accepted`, `queued`, `dispatched`, `completed`, `removed`, `rejected`,
`fenced_no_effect`, or `details_removed`. Empty evidence is used for `unknown`
and `details_removed`; the other states carry the native owner's
opaque evidence digest. `queued` is durable admission to the Session queue,
not a claim about its current contents or Agent delivery; consult the queue for
its current state. `removed` means the exact admitted Send was removed from the
queue before dispatch; its admission evidence remains present. Acceptance does not mean dispatch; dispatch records
local transport acceptance, not peer receipt. Completion is a successful
native Session callback with a recognized non-cancelled stop reason. Cancelled,
failed or malformed callbacks are recorded as unknown; this format has no
separate cancellation result. If that report fails or no callback arrives, the
last proven phase remains and the terminal outcome is unresolved. The archive
retains each known phase's evidence even when the current outcome becomes
unknown. A living owner retries its
unconfirmed phase or no-effect fence report on controller reattachment, without
repeating the action or changing the original fence evidence.
For a queued Send, the Session commits payload-free reports with queue changes
and retries journal delivery after interruption or editor restart. Unsettled
dispatch remains unknown; recovery never resends the instruction.
`fenced_no_effect` may be archived only after the native owner has proved no
effect and durably fenced late execution. Capture-service neither supplies
that proof nor authorizes a new attempt. Missing or damaged evidence returns
`unavailable`, never a claim that the operation was not sent. The journal holds
no payload or result copy. Its size is bounded; exhaustion refuses new evidence
instead of evicting existing records.

The desktop operator may use `phone-control remove-action-details --operation-id HEX16`
with the receiver running. An ordinary Send qualifies when its native Session
positively completed or its queued entry was removed before dispatch. Queue
controls qualify after their own native outcome completed. Send, question or
permission Answer, queue controls, ordinary Stop and Session creation also
qualify when the native owner durably proved no effect and fenced later
execution. For removed queued Sends, queue controls and fences, cleanup requires the archive and the
exact native-owner evidence to agree. Other action types, incomplete,
unconfirmed and rejected records remain intact.
The command retains the original identity, request bindings and read scope as
a permanent duplicate guard, removes archived phase evidence, and reports
`details_removed` with all evidence fields empty. Repeating the command is safe.
This state does not mean no effect, permit retry, change a phone grant or remove
the separate native-owner journal. A later queue change uses a fresh queue
revision and explicit review; cleanup never repeats the original operation.
Interrupted cleanup recovers under the
receiver's archive guard before reads or actions resume.

## Local controller channel

Follow the existing `attention_socket`/`run_socket` pattern: the receiver owns
an exclusively locked Unix listener, a mode-0600 socket in a private directory,
stale-socket collision checks, and a protected owner-only operator capability.
The connection is newline-delimited UTF-8 JSON, bounded as above; partial or
oversize frames close the connection. The capability file uses the existing
operator capability lifecycle and is never logged. This same-user channel is
not a claim of isolation against other unrestricted desktop-user processes.

The first client message is exactly `{v,type:"attach",capability:string}`;
the receiver validates the capability before registering the connection and
replies `{v,type:"attached",controller_id:hex16}`. A fresh random controller
ID belongs only to that connection; disconnect, disposal or receiver restart
invalidates it and all of its subjects. Reattach always allocates a new ID;
no new computer approval is needed for a still-approved grant. There is at most
one outstanding read per connection, so even a closed error response has an
unambiguous request. The attach capability is the existing 36-character
canonical lowercase UUID form. Neovim gives
each live Session a fresh random `subject_id`, never reuses it after disposal,
and checks its actual registry and configured Agent/project on every read.
Matching a phone navigation hint to that incarnation belongs to integration
(.1). A Session Attention item may carry a `phone_control` object containing
exactly `controller_id:hex16` and `subject_id:hex16`, captured from that Session
when the condition was emitted. It is a navigation hint, not read authority.
An item without this hint, or one whose controller or subject has disappeared,
cannot be rebound by its ACP or local Session ID. Opening it does not resolve
Attention; the protected response supplies the current Session state.

The Neovim client connects to `louiselm/workflow/phone-control.sock` beneath
`LOUISELM_CAPTURE_STATE_DIR`, or beneath `XDG_STATE_HOME` (default
`~/.local/state`) when that override is unset. The adjacent
`operator-capability` is the existing shared capability. The integration can
resolve a registry-owned Session with `require("louiselm").phone_control_subject(session)`;
the returned controller and subject identities are valid only for the current
connection and become unavailable on disconnect. Ordinary setup connects
automatically; `phone_control.enabled = false` disables the editor attachment.
The connection itself grants no phone access.

On a personal desktop with healthy receiver-bound stores, a new controller asks
for `{v:1,type:"attach_write",capability:string}`. The receiver offers
`{v:1,type:"registration_offer",controller_id:hex16,generation:hex16,receiver_pid:integer,receiver_namespace:string}`.
The controller opens a pinned identity for that process and a sleep-aware clock.
It passes the already-open process and editor status descriptors to the configured
capture executable for proc mount, identity and PID namespace verification, and
the clock descriptor for clock verification. It retains the process and clock
descriptors for the final synchronous Send checks. Missing or invalid verification
prevents write registration and the controller retries as read-only; the capture
executable must support `phone-control verify-process` and `verify-clock`.
The controller then sends a fresh
`{v:1,type:"register",controller_id:hex16,nonce:hex16}` and checks the matching
`{v:1,type:"registered",controller_id:hex16,generation:hex16,nonce:hex16}`
on the same socket. The receiver registers that exact connection under its
generation barrier; reconnecting creates a new controller and subjects. The
ordinary `attach` remains read-only. A receiver without an available write
registration returns the ordinary `attached` response; an older receiver can
still be used for reads after an unsupported write-attachment attempt.

The owner may explicitly associate a registered Bead Run controller with that
connection. The private receiver-to-controller probe is
`{v:1,type:"run_probe",controller_id:hex16,run_id:uuid}`. Its closed reply is
`{v:1,type:"run_probe",controller_id:hex16,run_id:uuid,state:"absent"}` or
`{v:1,type:"run_probe",controller_id:hex16,run_id:uuid,state:"found",run:LiveRun}`.
`LiveRun` is `{run_id:uuid,owner_id:hex16,registration_id:hex16,registration_revision:integer,admitted:boolean,status:string,phase:string,bead_index:integer,bead_total:integer,bead_id:string,sessions:[LiveRunSession],sessions_truncated:boolean}`;
`LiveRunSession` is `{subject_id:hex16,agent:string,status:string}`. At most 50
current registry-owned Sessions belonging to that exact Run object are returned;
the connection's subject identities change on reconnect. No ACP Session ID,
prompt or output is included. This probe is not a phone authorization: the
receiver must independently validate its response and fence current pairing,
grant, lease, source/checkout, full contributor scope and exact owner binding
before using it. Ambiguous or changed owners fail closed. Registration and
probing do not Start or authorize a Run.

For a read, receiver sends the controller exactly
`{v,type:"read_session",controller_id:hex16,grant:Grant,period:Period,proof:Proof,request:Request}`.
`Grant` is `{grant_id:hex16,grant_revision:integer,enrolled_key:hex65,read_key:hex65,projects:[string],agents:[string],groups:[string]}`;
projects are locally approved canonical absolute real paths, agents are exact
configured names, and groups are the four values above, each list unique and
bounded to 50. The controller derives the current Session's actual working
directory and Agent from its registry, resolves the directory to its canonical
real path, and requires the exact approved root or a descendant at a path-segment
boundary and an exact Agent match. Failure to resolve is `unavailable`, not a
permissive match. `Period` is
`{period_id:hex16,challenge_id:hex16,idle_expires_at_ms:integer,absolute_expires_at_ms:integer}`.
The grant and period are the receiver's current trusted local records, not
phone-provided claims. The receiver forwards the original proof, request and
payload unchanged. The controller verifies both signatures, key hash, receiver,
grant/revision, challenge-to-period binding, controller, subject, action,
payload digest and its own scope/state; the receiver has already consumed the
challenge and reserved the operation. The receiver rechecks its live period and
revocation immediately before protected delivery, regardless of displayed
timestamps. The authenticated connection and current local records supply
freshness; these timestamps or a Boolean alone never prove phone authentication.
Unavailable or ambiguous current state fails closed. Neither verification nor
the local transport grants authority to answer an ACP permission request.

The controller runs `louiselm-capture phone-control verify` asynchronously,
passing exactly one read or Send frame on standard input. The command loads
the local receiver key identity from the capture state directory and prints
exactly `{v:1,type:"verified"}` or the closed error object followed by a newline;
both are exit status zero. Internal I/O failures use a nonzero status. Missing
receiver identity is `unavailable`; verification never creates an identity.
For Send, it also loads the locally approved enrollment independently of the
forwarded frame and checks the grant, revision, both enrolled keys and complete
project/Agent/group scope. A missing or damaged enrollment is unavailable;
the verifier never creates one. The controller still checks its own live
controller, subject, project, Agent and state, and the receiver must check
current grant, lease and replay state before delivery or admission.

Success is the version-2 object `{v:2,type:"session_page",controller_id:hex16,subject_id:hex16,operation_id:hex16,revision:integer,status:string,stop_turn_id?:hex16,settings?:Settings,current_permission?:CurrentPermission,current_interactions?:CurrentInteractions,queue?:Queue,entries:[Entry],next_before:integer,complete:boolean,source:HistorySource}`.
The receiver returns this same closed object over HTTPS after the final authority
recheck. `revision` is nonzero and increases on any projected state/content
change within the subject. Status is one of `starting`, `ready`, `admitting`,
`configuring`, `preparing`, `prompting`, `running`, `waiting_permission`,
`cancelling`, `error`, `disposed`. A disposed subject returns `stale_subject`
instead of a page. `next_before=0` means no older page; otherwise it is the
exclusive sequence cursor. Sequence values are positive, unique, increasing
within this subject, and never identify entries of a replacement subject.
`stop_turn_id`, when present, identifies the exact active turn and is nonzero.
It is current-only, absent when idle, and does not itself authorize an action.
Saved pages discard it.
`Settings` is exactly `{model:string,effort:string,mode:string}`. Each is the
Agent-advertised current value's display name for the `model`, `thought_level`
or `mode` category, respectively; boolean options show their name and value.
An empty string (or absent `settings`)
means unavailable. Labels are at most 256 UTF-8 bytes with no ASCII control
characters. No other configuration option, configuration choice list or config metadata is projected.
The owner updates these values from confirmed config events and advances the
page revision when options change. A mode label is not a permission grant.
`CurrentPermission` is exactly `{title:string,options:[string],incomplete:boolean}`.
It is present only for the Session's active ordinary ACP permission request and
only while `status` is `waiting_permission`. It contains the displayed tool
title and offered choice labels, not raw tool input, option identifiers or a
responder. Each string is at most 8192 UTF-8 bytes, there are at most 50 choices
and choice labels total at most 16384 bytes. Empty fields and `incomplete=true`
indicate unavailable or shortened information and make the page incomplete. The owner advances the revision
on request, desktop response or cancellation, including replacement by a queued
request. A saved page discards this current-only field and labels its state as
historical; it cannot claim that an old request is still waiting. Labels are
inert and this projection grants no ability to answer the request.
`CurrentInteractions` is exactly `{entries:[Entry],incomplete:boolean}`. It is
present only while the Session owns pending structured questions or plan
reviews. Its entries are the same bounded question/plan projections and history
sequences as `entries`, including when their history is outside this page. At
most 50 entries and 65536 encoded entry bytes are projected; `incomplete=true`
reports missing, unsupported, omitted or shortened details. An empty list must
be incomplete. Overlapping sequences must have identical content. The owner
matches each entry to the exact pending interaction, not a reusable request ID,
and advances the revision on response or cancellation. Saved pages discard this
current-only field. It contains no callback or authority to respond.
`Queue` is the live Session owner's committed snapshot, exactly
`{revision:integer,paused:boolean,uncertain:boolean,entries:[QueueEntry],active?:QueueActive,replacement?:QueueReplacement,stop?:QueueStop}`.
Its revision is the native queue revision, distinct from the page revision;
every published queue change advances the latter and invalidates older pages.
`entries` contains at most 20 accepted ordinary waiting instructions in owner
order. `QueueEntry` is exactly `{id:hex16,text:string,truncated:boolean}`;
text is bounded to at most 512 UTF-8 bytes, shortened at a code-point boundary,
and is only the explicitly submitted display text. Shortened queue text marks
both its entry and the page incomplete. `QueueActive` is exactly
`{entry:QueueEntry,status:string}`, where status is `admitting`, `dispatched`,
`not_sent` or `uncertain`. `QueueReplacement` is exactly
`{entry:QueueEntry,status:string,cancellation:string,target_turn_id?:hex16,phone_operation_id?:hex16}`;
the two optional identities occur together for a phone reservation. Status is `cancelling`,
`acknowledged`, `admitting`, `dispatched`, `unsent` or `uncertain`, and
cancellation is `requesting`, `requested`, `acknowledged`, `completed`,
`not_sent` or `unknown`. The replacement is separate from ordinary waiting
places; dispatch is not completion. An uncertain snapshot does not claim an
unacknowledged proposal was accepted. `QueueStop` is exactly
`{target_turn_id:hex16,status:string}`. Status is `requesting`, `requested`,
`acknowledged`, `completed`, `failed`, `not_sent`, `unknown` or `vetoed`;
`completed` means the target completed without acknowledging cancellation.
Unacknowledged requests restore as `unknown` after restart. Neither Stop nor
its acknowledgement claims to undo prior changes.
No prompt blocks, contexts, routing data,
drafts, callbacks, or failure strings are sent. Saved pages discard the queue;
an offline page cannot claim a current queue. Reading does not change the queue;
read-key requests cannot renew the Act period.
An unknown cursor returns `stale_subject`. To keep a multi-page read on one
snapshot, use the first page's nonzero revision in subsequent requests.
`complete=false` means projected content for this page or its current state is
unavailable or omitted; additional older pages alone do not make it false.
`HistorySource` is exactly `{replay:string,archive:string,redaction:string,missing:boolean,truncated:boolean}`.
`replay` is `not_applicable` or `unverified`; ACP replay does not establish
completeness. `archive` is `unavailable` until an archive is bound by its
owner. `redaction` is `present` when exclusions are known, otherwise `unknown`;
unknown does not assert that no redaction occurred. `missing` identifies
unsupported or missing source material, and `truncated` identifies entries
shortened on this page. A complete page cannot have unverified replay, known
redaction, missing content or truncation. Clients combine page-local omissions
when assembling a snapshot and show the limitations with the content.
Return fewer than `limit` entries if necessary to keep the whole response
within the byte bound; a nonzero cursor must advance. An omitted entry can make
the page empty, or put the cursor before its first visible entry; such a page
sets `source.missing` and remains usable for the next bounded read. Never include unsubmitted
desktop drafts/Staged context, ambient files, raw ACP objects, arbitrary RPC,
Lua, shell or environment data.

Every `Entry` contains exactly the fields of one variant:

- `{kind:"message",seq:integer,role:string,text:string,truncated:boolean}`;
  role is `user` or `assistant`.
- `{kind:"tool",seq:integer,id:string,title:string,status:string,content:string,truncated:boolean}`;
  status is `pending`, `in_progress`, `completed`, `failed`, `cancelled`, or `unknown`.
  When a prompt ends cancelled, the Session marks its remaining open tools
  `cancelled`. Final tool updates received before the answer take precedence.
- `{kind:"question",seq:integer,request_id:string,question:string,options:[Option],mode:string,multi_select:boolean,truncated:boolean}`.
  Each `Option` is exactly `{label:string,description:string,preview:string}`;
  empty strings represent absent descriptions/previews. Options may be empty;
  mode is `default` or `plan` as advertised by the Agent.
- `{kind:"plan",seq:integer,request_id:string,text:string,truncated:boolean}`.

An entry's strings and arrays obey the common limits. If the owner must shorten
content to represent a single entry, it cuts only on a UTF-8 boundary and sets
`truncated=true`; never silently present shortened content as complete. Missing
or unsupported content must be indicated, not represented as an approval or a
successful action. Older history, richer projections and write operations are
separate slices and do not authorize exposing raw owner objects.

## Outcomes and fixtures

All failures on either transport are exactly `{v,type:"error",code:string}`;
there is no remote error text or additional field. The closed code set is:

| Code | Meaning |
| --- | --- |
| `unauthenticated` | Missing/invalid bearer, signature or key, altered digest, consumed challenge or replayed operation. |
| `expired` | Challenge, read period or Act period timed out. |
| `revoked` | Pairing, grant, read authority or Act authority was explicitly revoked. |
| `out_of_scope` | Current grant lacks the project, Agent or required group. |
| `stale_subject` | Controller/Session incarnation or expected revision no longer matches. |
| `unavailable` | Required owner, live state, storage or local channel cannot be established. |
| `malformed` | Invalid shape, duplicate/unknown field, size, number, key encoding or DER. |
| `unsupported` | Unknown version, type, action, enum or unavailable optional integration. |

Where multiple refusals apply, callers must not infer hidden protected state
from the chosen code. Return no protected content before full validation.

The shared test-only [fixture](../android/app/src/test/resources/phone-control-v1.json)
contains fixed private keys, exact bytes, signatures and valid/negative
contexts. **Never use those keys outside tests.** The proof vector was signed
with the JVM JCA provider; the request vector with `aws-lc-rs`; both Rust and
Android JVM suites verify both, rebuild the transcripts, and exercise altered
bytes/payload, wrong keys, stale challenge, cross-subject and replay. Random
fresh signatures are also exercised. The tests model freshness contexts only;
they do not claim that a production authority, real Keystore, local socket or
physical Android flow exists. Those are the downstream slices and .22.

## Native action journal

A journal begin, registration, socket write or timeout is neither Session
admission nor proof of no effect. The conditional admission and cutoff rule is
recorded in louiselm-qbr.12.4.10; uncertain operations retain their original
identity and cannot be replayed merely because a connection was lost.

Before reserving a verified write, capture may ask its attached controller for
the target's locally owned scope with the closed message
`{v:1,type:"action_scope",controller_id:hex16,subject_id:hex16,operation_id:hex16}`.
The response is `{v:1,type:"action_scope",controller_id:hex16,subject_id:hex16,
operation_id:hex16,project:string,agent:string}`. The controller resolves the
project from the exact live Session and rechecks the incarnation after path
resolution. This owner-only lookup carries no prompt and grants no action or
content authority; the receiver still checks the current grant and durably
reserves the write before forwarding it.

For unresolved earlier actions, the receiver may ask this live owner
`{v:1,type:"action_independence",controller_id:hex16,subject_id:hex16,operation_id:hex16,unknowns:[{operation_id:hex16,controller_id:hex16,subject_id:hex16}]}`.
The list contains at most 50 distinct archived operations. The closed reply
echoes the controller, target subject and new operation and contains
`independent:[hex16]`. It lists only operations whose old and new subjects are
both exact, distinct live Sessions owned by that controller. The same living
owner retains its own prior controller/subject bindings across reconnect; it
does not infer independence from a different random ID or an unavailable,
foreign or replaced owner. Disposed Sessions cannot supply that proof.

After that reservation, the receiver forwards the signed `send_prompt` or
`answer_question` frame
with the same fields as `read_session`. The controller verifies the signatures,
current Session and scope, and durably begins the exact owner operation. It
then replies `{v:1,type:"action_prepared",controller_id:hex16,subject_id:hex16,
operation_id:hex16}` without prompting. Under the same barrier used by cutoff,
the receiver checks current pairing, grant, storage and lease and registers one
fresh operation-bound gate on that original socket. It sends
`{v:2,type:"action_commit",controller_id:hex16,operation_id:hex16,gate_id:hex16,remaining_ms:integer}`.
The bound is at most five seconds and never extends either Act period
deadline. The owner starts a sleep-aware clock before the fresh receiver round
trip and, immediately before its native Session transition, consumes the gate
by writing `{v:2,type:"gate_use",controller_id:hex16,operation_id:hex16,gate_id:hex16}`
on the registered socket. It checks the pinned receiver is alive, the clock is
within the remaining bound, and the exact Session, revision and payload still
match. A failed later check has no Session effect. A successful transition may
be counted at the earlier gate check only under the conditions in .4.10.
Cutoff shuts that same socket before durable invalidation, so a gate check that
has not won before the cut cannot subsequently win.

The owner replies `{v:1,type:"action_result",operation_id:hex16,state:string,
code:string,evidence:hex32}` only after its evidence is durable. State is
`accepted` with an empty code, or `fenced_no_effect` with `expired`,
`stale_subject`, `busy`, or `unavailable`. Acceptance is not completion. A
disconnect, missing response, or failure to persist the owner report remains
unknown. These local messages are not phone endpoints, and a commit is valid
only for its prepared operation on the same live controller connection.

`louiselm-capture phone-control owner-journal` is a local storage helper for
the trusted native owner, not an HTTPS action or a source of phone authority.
It reads one bounded JSON object on stdin and returns one JSON object. Its
separate journal lives under `louiselm/workflow/phone-action-owner` in the
capture state root; it is not capture-service's action-history archive. The
caller must authenticate the request and establish the exact live owner,
canonical project and configured Agent independently.

The owner journal and capture archive each require a separate receiver-key-bound
guard in `louiselm/capture/tls`. It records the store kind, generation and
current snapshot digest outside the store and its lock. A missing or damaged guard,
missing store or lock, or an older store with a current guard is unavailable;
none initializes an empty history. The approved personal-desktop startup can
establish and reopen the paired stores; ambiguous or damaged established
state does not become a fresh installation. An interrupted update completes on restart only when its
guard and staged snapshots prove the exact update and preserve prior identities
and owner evidence; otherwise it remains unavailable. Capture-only work and
otherwise authorized phone reads do not depend on this archive.

The closed input is `{v:2,type:"begin",generation:hex16,identity:ActionIdentity}`,
`{v:1,type:"inspect",identity:ActionIdentity}`,
`{v:1,type:"inspect_phases",identity:ActionIdentity}`,
`{v:2,type:"fence",generation:hex16,identity:ActionIdentity,at_ms:integer}`, or
`{v:1,type:"report",identity:ActionIdentity,outcome:OwnerOutcome,at_ms:integer}`.
Version-1 begin and fence do not reserve evidence. Before using version 2, the
native owner must bind its exact controller, Act period and subject
incarnations to the generation; a generation supplied by capture or the phone
is not that binding. The helper reads the receiver identity locally and checks
the generation against both the receiver-bound barrier and the owner-store guard
while holding the barrier through the durable reservation. Begin and fence also
require the ready pairing generation and a matching current capture archive.
Detected store damage or a declared restore (`capture/phone-send-unavailable`
under the LouiseLM state directory) blocks new reservations across restart.
Inspection and reports for existing native identities can continue with an
intact journal and the required barrier even when the archive is unavailable.
The owner guard also
retains the original anchor and lock identities and the lock nonce independently;
an unbound guard, a replacement with a self-consistent anchor, missing or corrupt
barrier files, and stale or mismatched generations return unavailable. As with
the existing receiver guard, a consistent rollback of all matching local state
is not distinguishable without an external witness.
The journal helper alone does not authorize Send or recovery.
`ActionIdentity` contains exactly `operation_id`, `receiver_identity`,
`controller_id`, `subject_id`, `action`, `payload_hash`, `grant_id`,
`grant_revision`, `period_id`, `expected_revision`, `project`, `agent` and
`recorded_at_ms`, using the bounds and encodings above. The project and Agent
come from the native owner, never phone claims. `OwnerOutcome` is exactly
`"unknown"`, `{accepted:{evidence:hex32}}`, `{queued:{evidence:hex32}}`, `{dispatched:{evidence:hex32}}`,
`{completed:{evidence:hex32}}`, `{removed:{evidence:hex32}}`, `{rejected:{evidence:hex32}}`, or
`{fenced_no_effect:{evidence:hex32}}`. The fence form is permitted only after
the living native owner proves that a begun attempt had no effect and cannot
execute later; its durable begin prevents another begin but does not invalidate
an already outstanding native gate. The owner reports only a fact it has
established. No payload or prompt is stored.

Begin returns `{v:2,type:"begun"}` only after durable reservation, or
`{v:2,type:"existing",outcome:ExistingOutcome}` for an existing exact identity.
`ExistingOutcome` is `"unknown"` or an `OwnerOutcome`. A repeated begin never
permits another effect.
Inspect returns the same `existing` outcome for an exact identity without
creating a journal or reserving an absent operation. Missing or damaged records
return `unavailable`; different bindings return `conflict`. The reservation's
`recorded_at_ms` is retained metadata, not a request binding.

`inspect_phases` returns the closed object
`{v:1,type:"action_phases",outcome:OwnerOutcome,accepted_evidence:hex32-or-empty-string,dispatched_evidence:hex32-or-empty-string,completed_evidence:hex32-or-empty-string}`.
Each nonempty digest is retained owner evidence. It has the same exact-binding
and missing-store refusals as `inspect`. A later unknown never erases earlier
phase evidence or permits a no-effect fence after acceptance.

Fence returns `{v:2,type:"fenced",evidence:hex32}` only after it wins
reservation and the fence is durable; an already begun operation returns
`{v:2,type:"uncertain"}`. An existing fence returns its original evidence.
An `at_ms` before `recorded_at_ms` or beyond the integer bound is malformed and
does not reserve an operation. Report returns
`{v:1,type:"recorded"}` only after the owner outcome is durable. Errors are
`{v,type:"error",code:string}`, with `malformed`, `conflict` or `unavailable`;
the helper uses the recognized request version when available.
The owner must route every effect through begin for a winning fence to prove
that late delivery cannot execute; missing or damaged storage is never proof.

Capture's `reserve_session_prompt` checks retained unknown records and reserves
the new identity in one durable transaction. It accepts an exception only for
an operation the native owner has proved independent of this exact prompt.
Different controller, Session or operation IDs alone are not such proof;
missing or unavailable evidence cannot supply it.
