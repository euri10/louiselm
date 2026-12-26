# Phone-control wire contract

Pairing enables capture. Control also needs desktop approval and proof from
the enrolled phone. Capture verifies intent. Neovim owns Session policy,
state and admission. Trust the desktop account and enrolled app. This
protocol cannot isolate them from unrestricted same-user software or a
compromised phone.

- [Enroll and unlock](#enrollment-and-unlock-over-https) before
  [signing a request](#signed-request-and-first-payload).
- For Session writes see [Send](#send), [Answer](#answer),
  [queue and Stop](#queue-and-stop), [settings](#session-settings) and
  [creation](#create-a-session).
- For a refusal see [outcomes](#outcomes-and-fixtures). For a lost reply,
  [read action history](#action-history) with a fresh request. **Never
  replay a write.**
- For the desktop protocol see [controller registration](#local-controller-channel),
  [Session pages](#session-pages) and the [owner journal](#native-action-journal).

## Common rules

All network traffic uses the existing paired-device bearer and receiver-key-pinned
HTTPS. A bearer is necessary but insufficient for protected access. All messages
below are UTF-8 JSON objects, including nested objects. `v` is integer `1`
unless the object below specifies another version. The live Session page
uses version 5. `type` is the exact string shown.
Require exactly the listed fields unless marked optional. Reject duplicate
or unknown fields, implicit defaults, coercions and trailing
values. Accept null only where specified. Reject one-key grants and frames.
Unknown versions, message types, actions or enum values yield `unsupported`.
Unknown fields and invalid encodings yield `malformed`. New fields or
semantics require a new version. Sign the byte transcript, never reserialized JSON.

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
two distinct keys, projects, configured Agents and two independent groups on the computer.
No offer, submission, notification, or successful comparison is approval.

The first valid key pair binds the offer. Identical submissions are idempotent.
A different valid pair invalidates it. Local start and inspect use v2. Start
omits the digits and inspection returns a null code until both keys arrive.
Android saves the offer ID, expiry, pairing and key hashes without the code.
Only a pending reply for that offer matching both current local keys permits
comparison. After a lost reply check status without resubmitting.

All six HTTPS endpoints use POST with these exact request/response objects.
Errors use the outcome object below. `expires_at_ms` is an informational Unix
millisecond timestamp; the computer enforces expiry using its monotonic clock.

| Path | Request | Successful response |
| --- | --- | --- |
| `/v1/phone-control/enrollment/offer` | `{v,type:"enrollment_offer"}` | `{v,type:"enrollment_offer",enrollment_id:hex16,matching_code:string,receiver_identity:hex32,expires_at_ms:integer}` |
| `/v1/phone-control/enrollment/submit` | `{v,type:"enrollment_submit",enrollment_id:hex16,matching_code:string,enrolled_key:hex65,read_key:hex65}` | `{v:2,type:"enrollment_pending",enrollment_id:hex16,matching_code:string,enrolled_key_hash:hex32,read_key_hash:hex32}` |
| `/v1/phone-control/enrollment/status` | `{v:2,type:"enrollment_status",enrollment_id:hex16}` | `{v,type:"enrollment_granted",enrollment_id:hex16,grant_id:hex16,grant_revision:integer,enrolled_key_hash:hex32,read_key_hash:hex32,receiver_identity:hex32}` or `{v:2,type:"enrollment_pending",enrollment_id:hex16,matching_code:string,enrolled_key_hash:hex32,read_key_hash:hex32}` |
| `/v1/phone-control/challenge` | `{v,type:"challenge",grant_id:hex16,grant_revision:integer}` | `{v,type:"challenge",grant_id:hex16,grant_revision:integer,receiver_identity:hex32,challenge_id:hex16,challenge:hex32,expires_at_ms:integer}` |
| `/v1/phone-control/unlock` | `{v,type:"unlock",proof:Proof}` | `{v,type:"unlocked",grant_id:hex16,grant_revision:integer,period_id:hex16,idle_expires_at_ms:integer,absolute_expires_at_ms:integer,send_supported:boolean}` |
| `/v1/phone-control/end` | `{v,type:"end",grant_id:hex16,grant_revision:integer,period_id:hex16}` | `{v,type:"ended",period_id:hex16}` |

Status can also return exactly `{v:2,type:"enrollment_ended",enrollment_id:hex16,reason:string}`.
Local `cancel` v2 takes the device ID, enrollment ID and required boolean
`refuse`. True records `refused`, false records `cancelled`. Its v2
`enrollment_cancelled` reply echoes those three fields. At the deadline
`expired` wins. Keep only the last final reason per pairing in memory for
at most 120 seconds after the decision or deadline. A new offer, revocation
or restart can erase it earlier. Return it only for that authenticated
pairing and exact ID. Missing, invalidated, replaced or unknown offers
provide no evidence of a decision.

Check `send_supported` before reserving a Send identity. A missing value is
unknown and blocks a new Send. A read proof always returns false. True requires
an Act proof, Operate Sessions, healthy bound evidence stores and a live
registered write controller. Recheck all of these and the native gate on Send.
If replacing Act authority cuts an unsettled gate, the receiver waits briefly
for automatic registration and returns false on timeout. Idle registrations
retain their identity. Never rebind a cut registration to another target.

Persist the approved scope, nonzero revision, Act key (`enrolled_key`)
and read key (`read_key`). Retain the
revision counter of an old one-key record but require fresh enrollment.
Only `read` and `operate_sessions` grant rights. Capture accepts
`control_runs` and `saved_results` solely to validate stored scopes and
seals. It rejects them on new grants and never forwards them. Only local
approval selects roots and Agents. A phone cannot supply a working directory,
executable, environment or role to gain access. Changing the revision
invalidates proofs and periods. Disable workspace keeps capture. Forget phone
revokes both. Re-enabling requires fresh local approval.

If the persisted grant structure or a sealed base scope cannot be validated,
phone-control authority is unavailable for every phone; capture remains usable
and the damaged store is retained unchanged. Forget still revokes pairing,
fencing that phone. Recovery requires an explicit desktop operator action and
fresh enrollment; the receiver never derives or repairs scope from damaged
records.

### Local project administration

These messages use the authenticated desktop-only administration socket and
the existing operator capability. Only the desktop can use them.
Root and project IDs are private `hex16` identities.

- `{v:1,type:"project_roots",capability:string,after:hex16-or-empty-string}`
  returns `{v:1,type:"project_roots",roots:[{id:hex16,path:string}],next_after:hex16-or-empty-string}`.
  Roots are sorted by ID, at most four per page; the cursor is the last ID
  returned when more remain. Paths are local operator metadata, never phone
  list or push content. A listed root may be historical.
- `{v:1,type:"projects",capability:string,after:hex16-or-empty-string}`
  returns `{v:1,type:"projects",projects:[{id:hex16,path:string,root_ids:[hex16]}],next_after:hex16-or-empty-string}`.
  Projects are sorted by ID, at most four per page; paths and root IDs are
  private local operator metadata. Historical paths are not current identity proof.
- `{v:1,type:"project_offer",capability:string,path:string,confirm:string}`
  reviews one canonical project directory (at most 512 bytes). Empty
  `confirm` returns `{v:1,type:"project_offer",path:string,confirmed:"",choices:[{folder:string,offered:boolean,review:hex32}]}`.
  Each choice names a current containing root approved for read and
  operate_sessions. Approval alone never enumerates descendants. All
  phones sharing the chosen root are affected. To apply, send the same path
  with that choice's review in `confirm`. The receiver rechecks the directory,
  root, approval and project registry under lock. A stale review fails.
  Success echoes the review in `confirmed` with empty `choices`. An offer
  records or links the exact directory. Withdrawal hides it under that root
  from selection and rejects stale Create requests, preserving recorded
  relationships for existing Sessions and Attention. No grant changes.
- `{v:1,type:"register_project",capability:string,path:string,root_ids:[hex16]}`
  returns `{v:1,type:"project_registered",project_id:hex16}`. The operator
  explicitly selects the project and one or more current roots; each root must
  still be the recorded directory and contain the selected project. This
  records identity relationships only. Phone authorization remains independent.
- `{v:1,type:"link_project_roots",capability:string,project_id:hex16,root_ids:[hex16]}`
  returns `{v:1,type:"project_roots_linked",project_id:hex16}`. Each selected
  root and the project must still be the recorded current directories, and the
  root must contain the project. This grants no additional action permissions.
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
  Local errors use the version-1 closed error object below.

### Proof and working periods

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
the `read` group and permitting actions 1, 2, 12, 48–50 and 81–90. All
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

### Read a Session and acknowledge an answer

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

Action `89`, `mark_answer_seen`, requires the current read key, read period
and `read` group. It works on a read-only attachment. The normal signed
request binds the receiver, controller, subject, fresh operation ID and
`expected_revision` of the displayed page. Controller, subject, operation
and revision must be nonzero. The payload is exactly the byte `01` followed
by the 16 bytes of the nonzero `unread_turn_id`. Use `interaction=0`.
An Act proof is refused. Neither period is renewed.

Send once per view after the unlocked foreground phone displays the answer
identified by `answer_seq`. A fetch, list, copy, push, hidden view, older
page or offline copy cannot acknowledge it. Refresh from the owner after
success or uncertainty. Do not retry against a different revision or turn.

### Send

Action `3`, `send_prompt` version 1, requires `operate_sessions`. Use
`01 | text:utf8` with 1–4095 UTF-8 bytes and no NUL. The phone sends
only the reviewed text. It includes no desktop draft, Staged context or
skill selection. Set `interaction=1`. Use the nonzero page revision as
`expected_revision` and the exact nonzero controller and subject IDs.
The signed payload digest binds the action. It grants no authority.
The owner rechecks authority and readiness before admission. Idle Send
requires the exact page revision.

For Send during an active turn and for Stop and send, the signed revision
selects the review. Keep signing that original revision after a refresh.
The owner remembers up to 64 distinct newest-page revisions per live subject
with the same turn, status, permission, pending questions and plans, and
queue revision and pause state. A new request with identical labels is
still a different request. Discard these revisions when a newer review
changes those facts or the controller detaches.

When output advances the page, require a retained review and compare those
facts again at gate use. Refuse missing or incomplete request details,
other waiting permissions and unsettled or uncertain queue changes.
The local gate checks the resulting current revision without yielding.
The signature and both journals keep the original revision and text digest.
Never switch a busy submission to a later turn or to idle Send.

Native writes (3–11, 13, 14 and 51) return
`{v:2,type:"action_history",request_id:hex16,record:ActionRecord}`.
Both `request_id` and `record.operation_id` identify the write. Check
[the record](#action-history) for the actual outcome. Acceptance alone
does not prove completion. A missing or invalid owner reply or a failed
archive write cannot prove delivery. Reconcile with action 2.

Before reserving another prompt, the receiver refreshes unfinished owner
evidence. An unknown dependent operation blocks admission until a terminal
report or native proof of independence. A distinct Send can join the queue
while an earlier prompt is accepted or dispatched.

### Answer

Action `4`, `answer_question`, requires `operate_sessions`, `interaction=1`,
the nonzero displayed page revision in `expected_revision` and the exact
nonzero live controller and subject. Version 1 is
`01 | question_seq:u64 | option_index:u8`. The index is one-based (1–50)
in the displayed options. The owner must match the complete current request
and offered choice at the response transition. An ACP request ID alone
cannot identify it.

- For one single-choice question, use its positive history sequence
  (at most 2^53-1).
- For an ordinary ACP permission, set `question_seq` to the page revision.
  The owner must still be waiting for this permission. It checks the
  subject, revision, complete command when applicable, explanation, title,
  options, selected response and
  one-use gate. Verification alone cannot answer. The first valid response
  from either device wins.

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

### Queue and Stop

Actions 5–8 require `operate_sessions`, `interaction=1` and the exact
live Session. Set `expected_revision` to its nonzero displayed page revision.

| Action | Payload |
| --- | --- |
| 5 `queue_cancel` | `01 \| entry_id[16]` |
| 6 `queue_move` | `01 \| entry_id[16] \| position:u16` |
| 7 `queue_replace` | `01 \| entry_id[16] \| replacement:utf8` |
| 8 `queue_continue` | `01` |

Entry IDs are opaque `hex16`. Positions are one-based and big-endian.
Replacement text is 1–4095 UTF-8 bytes without NUL. Success advances the
page revision and returns v2 `action_history` with the durable record.
A stale revision or missing entry leaves the queue unchanged. Refresh before
trying again. A busy Session queues Send by default. Answer still responds
to the pending request.

Phone-authored waiting entries retain their original grant identity with the
computer-side queue. Before dispatch, the native owner obtains a one-use gate
from the receiver's owner-only administration socket. The receiver checks that
the same enrollment and scope still exist; it does not require or renew a read
or Act period. Disable or Forget cuts the gate, and unavailable or
invalid authority leaves the entry paused for review. The gate is consumed at
the native ACP transport boundary; neither client silently skips that entry.

Action `9`, `stop_turn`, requires `operate_sessions` and `interaction=1`. Use
`01 | turn_id:hex16` for the exact displayed turn. Its signed nonzero page
revision and one-use gate bind the current controller, Session, authority and
target. New output or a refresh does not invalidate Stop while that exact
turn is active. A different turn must never be stopped. Vetoing an
acknowledged replacement after cancellation requires the exact page revision.
The owner journals acceptance only after requesting Stop; acceptance is
not Agent acknowledgement. The shared queue pauses until the result arrives.
A confirmed cancellation or normal completion releases an empty queue.
Waiting instructions, including those added during Stop, still need Continue.
Lost or uncertain outcomes are reconciled without replay.

Action `10`, `stop_and_send`, carries `01 | turn_id[16] | text:utf8` and
`interaction=1`. The text is the explicitly reviewed frozen submission, 1–4079
bytes without NUL. The owner durably reserves it outside the 20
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
Action 11 reports dispatch at that boundary. Only its own replacement turn
can then establish completion or interruption. Action 10 records the target's
cancellation separately. A Stop can veto the replacement before dispatch.

After normal replacement completion, release the pause if the queue is
empty and certain. The next Send can go straight to the Agent. Older entries
and entries added during the pause still need Continue. Keep failures and
unresolved delivery paused for review. Both actions require `operate_sessions`. Action 10 uses the
[busy Send review](#send). Action 11 requires the exact current page revision.

### Session settings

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
`interaction=1` on the same Session and nonzero revision. Its payload is `01 | option:u8 |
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
LouiseLM permission.

Action `14`, `close_session`, requires both `read` and `operate_sessions`,
a registered writer and an Act signature. Use exactly payload `01`,
`interaction=1`, nonzero operation, controller and subject IDs and the
nonzero revision of a fresh newest action-1 page. Reading for Close never
sends action 89. The revision selects that review. The owner remembers its
turn, status, requests and queue revision, including replacements, and
compares them again at gate use. New Agent output alone does not refuse
Close. Refuse incomplete request facts, unsettled queue changes, stale
reviews and a second Disposal.
Confirm once for work, requests or queued instructions. Unread alone is quiet.

Use native begin and the same one-use gate as Stop. Acceptance records the
Disposal attempt after the callback. The acceptance digest is SHA-256 of
the ASCII string `louiselm-phone-owner-accepted-v1:OPERATION:SUBJECT` with
the two lowercase hex IDs substituted. On callback failure append `:queue`,
`:shutdown` or `:both` before hashing to identify the unconfirmed parts.
Keep that evidence with the subsequent unknown outcome. A missing callback
or unrecognized digest cannot identify the failed part. Only `completed`
after the Session callback proves both shutdown and saved queue disposition.
Verify both digests against the exact operation and subject. Completion uses
`louiselm-phone-owner-completed-v1:OPERATION:SUBJECT` without a failure suffix.
A failure leaves the outcome unknown.
Keep the operation through restart and check action 2 under read authority.
Never resend. A missing row cannot prove success. Recheck the live roster
separately. A fresh attempt requires a fence and another deliberate review.
See the [shared Close vector](../android/app/src/test/resources/phone-control-close-v1.json).

### Discover controllers, Sessions and projects

Action `48`, `list_controllers`, requires `read`. Its signed controller and
subject IDs are all-zero 16-byte values: this receiver-wide discovery request
has no Session target. The payload is `after_controller_id[16] | limit:u8`;
the all-zero cursor starts at the first page and limit is 1–50.
`expected_revision` is zero. Success is the closed object
`{v:2,type:"controller_list",operation_id:hex16,editor_state:string,roster_stamp:hex16,controllers:[hex16],next_after:hex16-or-empty-string}`.
Reject other versions and unknown fields. The opaque nonzero roster stamp
covers the entire roster across pages. It changes on receiver restart,
attachment, reconnect, membership or state change. Compare it on every page
and again before publishing a scan. Restart a changed scan from the beginning.

* `running` requires complete coverage and 1–50 attached controller IDs per
  page, even when there are zero Sessions. IDs are nonzero and strictly
  ascending. Return at most the signed limit. Only a full page with more
  results sets `next_after` to its last ID. Sign each Session list request for
  the exact controller. A continuation with no remaining IDs is stale.
* `stopped` requires confirmed exit of all observed editor processes and a
  fresh check for editors still awaiting attachment.
* `unknown` covers cold start, incomplete evidence and a live owner without
  its controller. Both `unknown` and `stopped` have no IDs and an empty
  cursor. Neither establishes an empty list of Sessions.

On Linux each configured transport binds a non-listening abstract socket
before connecting and keeps it through retries. The name is scoped by the
SHA-256 of the controller socket path, editor PID and transport instance. The receiver checks
these markers in its network namespace against process descriptors pinned
from authenticated Unix peers, including read-only attachments. Markers can
only veto a verdict. Neither a lost socket nor a missing marker proves exit.
No PID, process descriptor, path or marker travels to the phone. The signed
request, replay checks and read authority checks at delivery are unchanged.

Action `49`, `list_sessions`, requires `read`. The signed controller ID is
the exact attached incarnation and the subject ID is all zeroes. The payload
is `after_subject_id[16] | limit:u8`; the all-zero cursor starts at the first
page and limit is 1–50. `expected_revision` is zero. The controller verifies
the original phone proof and lists only live Sessions in the approved project
and Agent scope, using its actual registries. Success is the closed object
`{v:3,type:"session_list",controller_id:hex16,operation_id:hex16,list_revision:integer,unchecked:boolean,hidden_count:integer,sessions:[SessionSummary],next_after:hex16-or-empty-string}`.

The local list above remains v3. HTTPS requires v4 with one additional
field `operate_sessions:boolean`, checked as on a Session page for this
controller. Compare it across pages. Hide Close without a positive result.
Older apps reject v4 and newer apps reject v3. Pause phone use, update
capture-service first, then the plugin and restart Neovim, then update
Android before resuming. Roll back together. Older controllers refuse 14.

`hidden_count` is required on every page. It counts all live Sessions in
this controller excluded by the grant's Agent or project scope, once each.
Check the Agent first. For an approved Agent, count only a resolved project
outside the approved roots. An unresolved folder sets `unchecked` separately.
Send only the count. Never include a hidden Session's identity, folder,
Agent, name or state in rows, cursors or discovery logs. This grants no access.

Use an integer from 0 through 65535. Refuse overflow, missing counts and
older versions. A changed count advances `list_revision`. Compare both across
pages and on final verification. Sum once per controller after a successful
scan. Show positive totals below the cards, even with no visible rows.
Discard the total when the list expires, access ends or the scan fails.

`unchecked` is required on every page and covers the entire list. If the editor
cannot resolve a candidate project directory, omit that Session completely,
set `unchecked` to true and continue checking the others. Never put the omitted
Session in a cursor. Show a warning alongside verified rows, even when there
are none. Changes to this flag advance the revision. Resolve again on each read.

`list_revision` is positive and belongs to this controller incarnation. It
covers the entire scoped list, including rows outside this page. Advance it
when membership, project scope or card fields change, including an answer read
in Neovim. Compare it across pages and again before publishing a scan. Restart
from the beginning on a change. It is independent of the Session page revision.

Each `SessionSummary` requires `{subject_id:hex16,name:string,agent:string,
project:string,status:string,truncated:boolean,name_truncated:boolean}` and
permits only the following additional fields. Omit absent fields.

* `local_id` is the editor's own short name, `session-` and a positive number of
  up to six digits. It is a label for people. It repeats across editors and
  after a restart, so never use it to select a Session. Receivers and phones
  accept rows without it. Update both before the editor that sends it.
* `session_id` is the exact string copied by `:LouiselmSessionId`, the full
  Agent name followed by `/` and the nonempty ACP Session ID. Omit it until
  available or if the Agent label was shortened or the full value cannot be
  sent intact within 8,192 UTF-8 bytes. Shorten only for display on the phone.
* `unread_turn_id` is a nonzero `hex16` identifying the exact unread completion.
  Only its absence from a valid v3 row indicates read. A disposing Session
  cannot have an unread answer.
* `failure` is `error`, `usage_limit` (confirmed error of category `limit`) or
  `warning` from the typed Session failure. No failure text, messages or drafts
  travel in discovery.
* `failure_resets_at` is an optional positive Unix timestamp, present only for
  `usage_limit` when the Agent supplied a validated reset time. The service
  accepts whole seconds from 1 to 253402300799. Its absence does not imply a
  reset schedule.

Name, Agent and canonical absolute working directory labels are each bounded
to 512 UTF-8 bytes. Preserve whole code points. Set `truncated` if any label
was shortened. Set `name_truncated` only for a shortened name, which also
requires `truncated`. Copy the name only when present and intact. Status is
one of `starting`, `ready`, `admitting`, `configuring`, `preparing`, `prompting`,
`running`, `waiting_permission`, `cancelling`, `disposing` or `error`.

Return at most the signed limit in strictly ascending raw subject ID order
after the cursor. A page may end early to fit the socket line bound. When
more authorised rows remain, `next_after` must equal the last returned
subject ID, otherwise it is empty. The exact controller and subject IDs
select the live target. Neither copy field selects a target. A removed or
replaced Session or controller cannot select its successor. The receiver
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
grant. The receiver reports `operate_sessions=true` only when the grant
includes that group, this exact controller has a current write registration
and the receiver's action evidence is available. This hint grants no authority. Pairing, grant,
read or Act period and exact controller are rechecked before delivery. This read
does not start an Agent, create a Session or send an instruction.

For these discovery actions, `interaction` may be one only for an explicit
phone action; automatic page continuation and background reads use zero.

### Create a Session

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

### Voice history and jobs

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

Actions `52`–`57` and `80` are retired. Requests from an older phone for
prepared Runs, Run details, linked conversations or saved reviews receive
HTTP 400 with the closed `unsupported` error. No controller is contacted.

### Notification navigation

The FCM data message contains only the decimal `generation`. Before attempting
delivery, Capture records the eligible source operations and their original
routing keys in the paired device's private registration. A reference is a
random nonzero hex16. It can recur for another event on the same controller
and subject. It can never move to another incarnation. The receiver stores
at most 50 recent events and 50 wake generations per device. References
expire after 24 hours. The next delivery prunes expired records.
Retries of a generation keep the original binding. Rotation or removal of
the registration invalidates its references.

A paired installation may POST `{"v":1,"generation":N}` to
`/v1/attention/wake` over pinned HTTPS with its pairing bearer. The closed
reply is `{v:1,generation:N,references:[{generation:G,reference:hex16}]}`.
The receiver includes earlier unexpired events through N in generation order
to cover collapsed deliveries. An unknown or expired N returns no references.
No Session metadata or routing keys are returned here. This operation neither
opens a read period nor changes Attention.

Action `90` (`resolve_notification`) is a receiver-only signed read. A tap uses
the unlocked read key, a fresh operation ID, zero controller and subject,
`expected_revision=G`, `interaction=1` and payload `01` followed by the 16
reference bytes. Require the exact pairing, approved read grant, active read
period and matching generation. Return
`{v:1,type:"notification_target",request_id:hex16,controller_id:hex16,subject_id:hex16}`
or `stale_subject` for a missing binding. These opaque keys only route the
subsequent signed `read_session`. The editor checks the exact live incarnation,
project and Agent before returning content. Neither resolution nor delivery
acknowledges an answer or decides a request.

The passive form of action `90` checks alerts after a current foreground
read. Use the same signed read authority and zero routing keys, with
`interaction=0`, `expected_revision=0` and payload `02` followed by 1–50
distinct nonzero 16-byte references. The closed reply is
`{v:1,type:"notification_check",request_id:hex16,cleared:[{reference:hex16,generation:G,controller_id:hex16,subject_id:hex16}]}`.
For each supplied reference, Capture reports only its latest unexpired
binding with an exact target, and only if a later Attention snapshot has
no outstanding operation for that reference or target, including items
with delivery disabled. An omitted reference proves nothing.

The phone also requires the same pairing, generation and target in a
fresh authorized view with no unread answer or pending request. It can
then cancel that alert locally. This check never changes Attention, sends
a receipt, extends a period or wakes a closed app.

### Recorded Attention and dismissal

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

### Action history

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

A retained record returns `{v:2,type:"action_history",request_id:hex16,record:ActionRecord}`.
If an attempt never reached reservation, even before an upgrade, the signed
one-record lookup can instead return
`{v:2,type:"action_excluded",request_id:hex16,receiver_identity:hex32,operation_id:hex16,at_ms:integer,evidence:hex32}`.
This requires a current grant with both `read` and `operate_sessions`. There
is no recorded project, Agent or payload to return. The receiver checks for
active delivery, then rechecks both journals under the generation barrier.
If neither contains the action, the archive durably excludes the entire ID.
Every future reservation and native begin checks that exclusion. A repeated
lookup returns its original timestamp and digest. Exclusions do not appear in
history pages. A lookup failure, including missing or damaged storage, grants
no such proof.

Match the request ID, receiver and original pending operation ID before using
the exclusion as `fenced_no_effect` for that local attempt. Keep the text for
review. A fresh Send still requires a Session refresh and explicit submission.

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
dispatched_evidence:hex32-or-empty-string,completed_evidence:hex32-or-empty-string,
replacement?:ReplacementLink}`.
Match the original operation and period IDs against the pending write.
The lookup has its own identity.

Include `replacement` only for these two actions. Android requires it for both.

- Action 10 carries `{target_turn_id:hex16}`.
- Action 11 carries `{target_turn_id:hex16,entry_id:hex16,original_operation_id:hex16}`.
  Reconstruct the dispatch payload and match its digest to `payload_hash`.

All three IDs must be nonzero. They survive queue settlement and contain no
instruction text.

State is `unknown`, `accepted`, `queued`, `dispatched`, `interrupted`, `completed`, `removed`, `rejected`,
`fenced_no_effect`, or `details_removed`. Empty evidence is used for `unknown`
and `details_removed`; the other states carry the native owner's
opaque evidence digest. `queued` is durable admission to the Session queue,
not a claim about its current contents or Agent delivery; consult the queue for
its current state. `removed` means the exact admitted Send was removed from the
queue before dispatch; its admission evidence remains present. Acceptance does not mean dispatch; dispatch records
local transport acceptance, not peer receipt. For a prompt, completion requires a
successful native callback with a recognized non-cancelled stop reason.

`interrupted` requires a confirmed cancellation or error reply such as a
usage limit from the Agent for this exact dispatched turn in a live Session.
A stop reason that this version does not know counts too: the turn ended, but
nothing proves that it completed.
Keep the interruption digest and dispatch evidence. Leave completion evidence
empty. Require the following earlier phases in order.

| Action | Required owner phases | `accepted_evidence` |
| --- | --- | --- |
| 3, direct Send | accepted, dispatched | acceptance digest |
| 3, queued Send | queued, dispatched | queue admission digest |
| 11, replacement | dispatched | empty |

Action 11 has no acceptance phase of its own. Never borrow evidence from
action 10 or from another turn. The operation cannot execute again.
Earlier effects remain unknown. Allow a new Send. Show the
retained instruction and warn that it may have run. Send again restores it
for review in an empty composer. Only an explicit Send with fresh authority,
revision and operation ID can submit it. Drop it removes the local copy after
confirmation and leaves the history and any newer text intact.

Never infer interruption from a timeout, a crash, an unknown result after
dispatch, or a queue or replacement state. Failed or malformed callbacks
without that Agent reply stay unknown. Explain that an unresolved
instruction may still run and withhold both choices.

If a report fails or no callback arrives, keep the last proven phase.
Unknown outcomes never erase earlier evidence. A live owner retries
unconfirmed reports or fences on reattachment with the original evidence.
For queued Sends and replacements, commit payload-free reports with queue
changes. Bind dispatch and terminal digests to the operation and its own
turn. Retry journal delivery even after editor restart. An unfinished
dispatch recovered from a dead owner stays unknown and blocks dependent
actions. Never resend the instruction.

For upgrades from fd9bc8ee, keep action history v2. Pause phone actions.
Update capture-service and its journal helper together, then Android, then
the plugin and restart Neovim. The new readers accept existing records.
A reader update alone leaves the old owner's behavior unchanged. The old
helper rejects the new interruptions and the old receiver can reject a
journal containing them. An old phone understands interrupted action 3
but rejects history containing interrupted action 11. Update readers before
enabling the new owner. Keep older unknown or dispatched records as written
unless exact owner evidence arrives. Never infer an end from an empty queue.

`fenced_no_effect` may be archived only after the native owner has proved no
effect and durably fenced late execution. The receiver tracks delivery before
reservation through the last exchange. A concurrent history check cannot
fence an active delivery. After a failed exchange, on signed history reads
and before probing independence on a new Session action, it may ask the
same native journal to fence an exact phase-free unknown. Under the shared
generation barrier the journal atomically excludes begin or finds an existing
reservation. Only a winning or already durable fence can be archived as no
effect. A begun operation stays unresolved until the owner reports its result.
If the archive write fails, a later check can import the original proof.

This covers every write using native begin (3–11, 13, 14 and 51). For 10 it
excludes reserving the replacement and requesting Stop. For 11 it excludes
only the exact dispatch, without settling the linked Stop or releasing the
replacement. Creation retains its separate project and Agent guard. Reads,
voice and notification operations do not use this journal.
Missing or damaged evidence returns
`unavailable`, never a claim that the operation was not sent. The journal holds
no payload or result copy. Its size is bounded; exhaustion refuses new evidence
instead of evicting existing records.

### Remove action details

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

The receiver owns an exclusively locked Unix listener. Use a mode-0600
socket in a private directory. Check for stale collisions. Close on partial
or oversized newline-delimited UTF-8 JSON. Never log the owner-only operator
capability, a 36-character canonical lowercase UUID.

Neovim connects automatically to `louiselm/workflow/phone-control.sock`
under `LOUISELM_CAPTURE_STATE_DIR`, falling back to `XDG_STATE_HOME`
(default `~/.local/state`). Read the shared `operator-capability` beside it.
Start each connection with one of these frames.

- `{v:1,type:"attach",capability:string}` requests reads only. With
  `phone_control.enabled = false` Neovim always uses this frame, including
  retries. It refuses registration offers and writes even with an Act period.
- `{v:1,type:"attach_write",capability:string}` requests write registration.
  An enabled controller can fall back to reads on an older receiver.

The receiver checks the capability before registration. A read attachment
or unavailable write registration returns
`{v:1,type:"attached",controller_id:hex16}`. Allow at most one outstanding
read per connection so even a closed error is unambiguous. Attachment alone
grants no phone access.

Each connection has a fresh random controller ID. Neovim assigns a fresh
random subject ID to each live Session. Get both for a registry-owned Session
with `require("louiselm").phone_control_subject(session)`. Disconnect or
receiver restart invalidates all these IDs. Disposal retires the subject.
Reattachment needs no new approval for a still-approved grant.

A Session Attention item may carry a `phone_control` object containing
exactly `controller_id:hex16` and `subject_id:hex16`, captured from that Session
when the condition was emitted. It is a navigation hint, not read authority.
An item without this hint, or one whose controller or subject has disappeared,
cannot be rebound by its ACP or local Session ID. Opening it does not resolve
Attention; the protected response supplies the current Session state.

With healthy receiver-bound stores on a personal desktop, the receiver
answers `attach_write` with
`{v:1,type:"registration_offer",controller_id:hex16,generation:hex16,receiver_pid:integer,receiver_namespace:string}`.
The controller opens a pinned identity for that process and a sleep-aware clock.
It passes the already-open process and editor status descriptors to the configured
capture executable for proc mount, identity and PID namespace verification, and
the clock descriptor for clock verification. It retains the process and clock
descriptors for the final synchronous gate checks. Missing or invalid verification
prevents write registration and the controller retries as read-only; the capture
executable must support `phone-control verify-process` and `verify-clock`.
The controller then sends a fresh
`{v:1,type:"register",controller_id:hex16,nonce:hex16}` and checks the matching
`{v:1,type:"registered",controller_id:hex16,generation:hex16,nonce:hex16}`
on the same socket. The receiver registers that exact connection under its
generation barrier.

For action 1 the receiver sends the controller
`{v,type:"read_session",controller_id:hex16,grant:Grant,period:Period,proof:Proof,request:Request}`.
`Grant` is `{grant_id:hex16,grant_revision:integer,enrolled_key:hex65,read_key:hex65,projects:[string],agents:[string],groups:[string]}`;
projects are locally approved canonical absolute real paths, agents are exact
configured names, and groups are `read` and `operate_sessions`. Each list
has at most 50 unique values. On every read, derive the Session’s working
directory and Agent from its registry. Resolve the canonical path. Require the exact approved root or a descendant at a path-segment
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
passing one read or native write frame on standard input. The command loads
the local receiver key identity from the capture state directory and prints
exactly `{v:1,type:"verified"}` or the closed error object followed by a newline;
both are exit status zero. Internal I/O failures use a nonzero status. Missing
receiver identity is `unavailable`; verification never creates an identity.
For writes (3–11, 13, 14, 51), it independently reads the local enrollment.
It checks the grant, revision, both keys and complete forwarded scope,
including `operate_sessions` and, for action 13, `read`. A missing or
damaged store is unavailable. A missing or mismatched grant fails
authentication. The verifier never creates an enrollment. Live owner and
receiver checks still apply. Recheck grant, lease and replay state before
delivery or admission.

### Session pages

Success for `read_session` is the version-5 object `{v:5,type:"session_page",controller_id:hex16,subject_id:hex16,operation_id:hex16,revision:integer,status:string,unread_turn_id?:hex16,answer_seq?:integer,failure?:string,failure_resets_at?:integer,stop_turn_id?:hex16,settings?:Settings,project_path?:string,context?:Context,limits:Limits,current_permission?:CurrentPermission,current_interactions?:CurrentInteractions,queue?:Queue,exchange_user?:Entry,entries:[Entry],next_before:integer,complete:boolean,source:HistorySource}`.
The receiver validates the local object and rechecks authority before delivery.
The closed HTTPS reply adds `operate_sessions:boolean` with the same meaning as
in `selection_list`. It can change independently of the Session revision.
An unavailable write path leaves reads intact. Saved copies omit the field.
Only a positive live result can offer actions. Each action still needs a
current Act period and its own admission checks. `revision` is nonzero and increases on any projected state/content
change within the subject. Status is one of `starting`, `ready`, `admitting`,
`configuring`, `preparing`, `prompting`, `running`, `waiting_permission`,
`cancelling`, `disposing`, `error`. A disposed subject returns `stale_subject`
instead of a page. `next_before=0` means no older page; otherwise it is the
exclusive sequence cursor. Sequence values are positive, unique, increasing
within this subject, and never identify entries of a replacement subject.

`failure` is exactly `error`, `usage_limit` or `warning` from the typed
Session failure. A confirmed limit is an error with category `limit`.
`failure_resets_at` is optional and has the same meaning as in discovery.
`unread_turn_id` is the nonzero ID of the unread completion, independent
of the last prompt. These two fields agree across pages of one revision.
Only a newest page (`before=0`) with that ID can carry `answer_seq`. It
names a positive sequence of a nonempty, untruncated assistant message on
this page. The owner maps the completed answer's exact transcript entry
to the history entry and checks the full text. A replayed answer, streaming
output and omitted or partial answers cannot supply this sequence. The page's
`source` flags describe the whole Session and stay set after a resume. They
do not block an intact live answer.

On a newest read with room for at least two entries the owner reserves
space for the last user message alongside the newest output. When it falls
outside the contiguous page, `exchange_user` carries that same bounded user
message. Its sequence must precede the nonzero `next_before`. The entries
then contain no user message. The extra message counts against the requested
limit, byte budget and truncation flags. It leaves the cursor unchanged.
Show the intervening gap until older pages reach the original message,
then show the original once. Never send this field on a continuation.

Encrypted copies with thinking or an out-of-page prompt use the local
`saved_session_page` v1 type. Other copies and draft selections retain the
existing `session_page` v2 subset. Both exclude live controls, unread IDs,
answer sequences and failure flags. Only the local decoder reads either
format. Draft selections exclude thinking and the extra prompt field.

For deployment, pause phone reads, update the receiver first, then the
plugin and restart Neovim, then update the phone before resuming reads.
Deploy all three from the same build. This rollout combines HTTPS list v4 (local list v3)
with page v5 on both transports. Build 82cf30f3 already uses page v4.
Reject mismatches even on direct opens and pages without permissions. Roll back all three together. Older apps
cannot read the new encrypted page variant.

For action 89 the receiver forwards the same signed frame as for action 1
with `type:"mark_answer_seen"`. The controller verifies it, resolves scope
and requires an eligible page for this subject, revision and turn. It replies
locally with `{v:1,type:"answer_seen_prepared",controller_id:hex16,operation_id:hex16}`.
This changes nothing. After rechecking pairing, the reserved read, grant,
lease and attachment the receiver sends
`{v:1,type:"confirm_answer_seen",controller_id:hex16,operation_id:hex16}`
as the next request on that connection. A different request or detachment
invalidates preparation. The controller checks the exact Session, scope,
revision and unread completion again without yielding before calling
`mark_answer_seen`. A stale target returns `stale_subject`. Only the matching
`turn_ready` condition clears. Permissions and other Attention stay unchanged.

The closed success reply is
`{v:1,type:"answer_seen",controller_id:hex16,subject_id:hex16,operation_id:hex16,turn_id:hex16,revision:integer}`.
All IDs must match the request, including `turn_id` from the payload.
The revision must exceed `expected_revision`. The receiver rechecks read
access before delivery. A lost reply does not undo the owner change.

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
Use the exact action-49 row for this controller and subject on every
live read, including notification entry and refresh. Never use saved metadata
as live identity. For a canonical project path longer than the 512-byte
list label, send the full authorized absolute path in `project_path`
(up to 8192 UTF-8 bytes). Never treat a shortened prefix as a folder.
Only an intact `session_id` may be copied as the Session ID.

`Context` is exactly `{used:integer,size:integer,percent:integer,stale:boolean}`.
Size is positive. Neovim supplies its rounded occupancy from 0 to 100.
Omit unavailable readings. `Limits` is exactly
`{status:string,summary?:string}`. Use `unknown`, `unsupported`, `unavailable`,
`unlimited`, `loading`, `fresh` or `stale`. Only fresh, stale and loading
may have a nonblank summary (at most 2048 bytes). Fresh requires one.
The owner selects and formats the windows from the configured Agent's
existing report. Label stale and refreshing snapshots explicitly. Readings
are observations at read time, like write availability. Refresh them even
at the same history revision. Never save them or use them for admission.

`CurrentPermission` is exactly `{kind:string,title:string,options:[string],incomplete:boolean,command?:string,reason?:string}`.
Kind is `command` for command, execute or shell. Treat command arguments
without a recognized kind as an incomplete command. Otherwise use `other`. Only
a command can carry `command`, the editor's exact JSON display of 1–50
nonempty argv strings with a nonblank executable. Keep quotes, escapes and argument boundaries intact.
An absent, invalid or oversized command on a command request requires
`incomplete=true`. Omit malformed or overlong command or reason in full
and require a decision in Neovim. The optional nonblank reason is the
Agent's explanation. Neither it nor the command belongs in notifications,
logs or saved copies. Recheck completeness at Answer. See the
[shared examples](../android/app/src/test/resources/phone-session-facts.json).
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

### Queue snapshot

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

### History and incomplete pages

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
- `{kind:"thinking",seq:integer,text:string,truncated:boolean}` carries
  contiguous Agent thought text in transcript order under the same signed
  action 1 and exact Session read checks as a message. It has no role and
  cannot supply an answer sequence, receipt, Attention item, notification,
  log, list preview or draft selection.
- `{kind:"tool",seq:integer,id:string,title:string,status:string,content:string,truncated:boolean}`;
  status is `pending`, `in_progress`, `completed`, `failed`, `cancelled`, or `unknown`.
  A failed call the Session confirmed never ran because it was denied carries
  two additional fields together, `outcome:"denied"` and `reason:string`.
  The reason is the shared short explanation, at most 73 Unicode scalar
  values including any ellipsis, nonblank with no control characters.
  Other statuses, nulls, a lone field and unknown outcomes are invalid.
  Without both fields a legacy call keeps its status. The phone never infers
  a denial from title, exit code or output. A newer status replaces the outcome.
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
successful action. Never expose raw owner objects.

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

A receiver restart drops pending challenges and both working periods. A
previously signed unlock or request can then return HTTP 401 with
`unauthenticated`. Discard working authority and refresh with a fresh
challenge. Never replay a write. This refusal alone does not revoke the
saved approval or offline copies. For a suspected Forget, only an exact
`unknown_pairing` response from the pinned `POST /v1/pairing-status` for the
same pairing confirms it. Older receivers and failed checks leave approval
intact. A confirmed Forget or grant revocation clears that approval and
its offline Session copies. The phone retains its recordings.

The shared test-only [fixture](../android/app/src/test/resources/phone-control-v1.json)
contains fixed private keys, exact bytes, signatures and valid/negative
contexts. **Never use those keys outside tests.** The proof vector was signed
with the JVM JCA provider; the request vector with `aws-lc-rs`; both Rust and
Android JVM suites verify both, rebuild the transcripts, and exercise altered
bytes/payload, wrong keys, stale challenge, cross-subject and replay. Both
also exercise fresh signatures. These tests model freshness. They cannot
establish production authority, Keystore, socket or physical phone behavior.

## Native action journal

A journal begin, registration, socket write or timeout proves neither
admission nor absence of effect. Keep the original operation ID after
connection loss. Do not replay.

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
`independent:[hex16]`. The target owner checks the exact live Session.
Each Session retains every controller and subject binding allocated over its
lifetime, including reconnects and controller rebuilds. The owner can prove
a distinct live Session, a retired binding of another Session, or a foreign
controller binding outside the target’s complete binding history independent.
An earlier binding of the target itself remains dependent. For more than 50
operations, repeat this exchange in batches before atomically rechecking
every unresolved operation at reservation. A receiver must
never infer independence just from changed IDs or a lost connection.

After reservation, forward the [controller frame](#local-controller-channel)
with the type matching the signed action (3–11, 13, 14 or 51). For action 51
only, add `create_project:{id:hex16,path:string,agent:string}`. Use the
signed project ID and Agent and the locally resolved path. The controller
checks signatures, scope and the exact Session or creation target. It
durably begins the owner operation and replies
`{v:1,type:"action_prepared",controller_id:hex16,subject_id:hex16,
operation_id:hex16}` without prompting. Under the same barrier used by cutoff,
the receiver checks current pairing, grant, storage and lease and registers one
fresh operation-bound gate on that original socket. It sends
`{v:2,type:"action_commit",controller_id:hex16,operation_id:hex16,gate_id:hex16,remaining_ms:integer}`.
Use 1–5000 ms. Never extend either Act period deadline. Start the sleep-aware clock
before the fresh receiver round trip. Just before the native Session
transition, the owner consumes the gate
by writing `{v:2,type:"gate_use",controller_id:hex16,operation_id:hex16,gate_id:hex16}`
on the registered socket. It checks the pinned receiver is alive, the clock is
within the remaining bound, and the exact Session, action-specific review
and payload still match. A failed later check has no Session effect. A successful transition may
be counted at the earlier gate check only under the conditions in
louiselm-qbr.12.4.10.
Cutoff shuts that same socket before durable invalidation, so a gate check that
has not won before the cut cannot subsequently win.

The owner replies `{v:1,type:"action_result",operation_id:hex16,state:string,
code:string,evidence:hex32}` only after its evidence is durable. Use an empty
code for `accepted` or for these action-specific states.

| State | Action |
| --- | --- |
| `queued` | 3 |
| `dispatched` | 11 |
| `completed` | 5–8 |

For `fenced_no_effect`, require `expired`, `stale_subject`, `busy` or
`unavailable`. This result can also replace `action_prepared` when the
owner refuses before commit. Acceptance alone does not prove completion.
A disconnect, missing response or failed owner report leaves the outcome
unknown. These local messages are not phone endpoints, and a commit is valid
only for its prepared operation on the same live controller connection.

### Owner journal commands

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
`{completed:{evidence:hex32}}`, `{interrupted:{evidence:hex32}}`, `{removed:{evidence:hex32}}`, `{rejected:{evidence:hex32}}`, or
`{fenced_no_effect:{evidence:hex32}}`. The fence form is permitted only after
the living native owner proves that a begun attempt had no effect and cannot
execute later; its durable begin prevents another begin but does not invalidate
an already outstanding native gate. The owner reports only a fact it has
established. No payload or prompt is stored.

Begin returns `{v:2,type:"begun"}` only after durable reservation, or
`{v:2,type:"existing",outcome:ExistingOutcome}` for an existing exact identity.
A repeated begin never permits another effect. Inspect returns
`{v:1,type:"existing",outcome:ExistingOutcome}` without creating a journal
or reserving an absent operation. Both use the `OwnerOutcome` values
above, including `"unknown"`. Missing or damaged records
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
