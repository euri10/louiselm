//! Deterministic measured integration, not a wrapper for a vendor Agent.
//!
//! Ordinary stdin bytes are echoed. A record separator introduces one bounded
//! JSON capability request terminated by newline. Only this native process opens
//! its own capability socket; it never executes commands or loads workspace code.
//! An opening JSON brace selects the offline ACP fixture protocol.

#[path = "tool_fixture/acp.rs"]
mod acp;
#[path = "tool_fixture/beads.rs"]
mod beads;
#[path = "tool_fixture/channel.rs"]
mod channel;
#[path = "tool_fixture/provider.rs"]
mod provider;
#[path = "tool_fixture/recovery.rs"]
mod recovery;
#[path = "tool_fixture/skill_masks.rs"]
mod skill_masks;

use louiselm_skills::launch_protocol::{
    CommandOperation, MAX_PROTOCOL_MESSAGE_BYTES, ProtocolMessage, decode_message,
};
use std::{
    io::{self, BufRead, Read, Write},
    process::ExitCode,
};

fn run() -> io::Result<()> {
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    let mut channel = None;
    let mut retained_provider = None;
    let mut byte = [0];
    let mut counter = 0_u64;
    while input.read(&mut byte)? != 0 {
        if byte[0] == b'{' {
            return acp::run(io::Cursor::new(byte).chain(input), &mut output);
        }
        // Explicit fixture reconnect after authorized Resume; never retry a
        // possibly executed command automatically across a disconnected channel.
        if byte[0] == 0x1f {
            channel = None;
            output.write_all(b"\x1f\n")?;
            output.flush()?;
            continue;
        }
        if byte[0] == 0x1d {
            recovery::handle(&mut input, &mut output, &mut counter)?;
            continue;
        }
        if byte[0] == 0x1c {
            beads::inspect(&mut output)?;
            continue;
        }
        if byte[0] == 0x1b {
            provider::exchange(&mut input, &mut output, &mut retained_provider)?;
            continue;
        }
        if byte[0] == 0x1a {
            skill_masks::inspect(&mut output)?;
            continue;
        }
        if byte[0] != 0x1e {
            counter = counter
                .checked_add(1)
                .ok_or_else(|| io::Error::other("fixture counter exhausted"))?;
            output.write_all(&byte)?;
            output.flush()?;
            continue;
        }
        let mut bytes = Vec::new();
        (&mut input)
            .take((MAX_PROTOCOL_MESSAGE_BYTES + 1) as u64)
            .read_until(b'\n', &mut bytes)?;
        if bytes.len() > MAX_PROTOCOL_MESSAGE_BYTES {
            return Err(io::Error::other("oversized fixture request"));
        }
        let message = decode_message(&bytes).map_err(io::Error::other)?;
        if !matches!(&message, ProtocolMessage::ToolExecution(_))
            && !matches!(&message, ProtocolMessage::Command(message) if matches!(message.operation, CommandOperation::Delegate { .. } | CommandOperation::StatusRequest {} | CommandOperation::SkillRequest { .. } | CommandOperation::BeadsMutation { .. }))
        {
            return Err(io::Error::other("unsupported fixture request"));
        }
        if channel.is_none() {
            channel =
                channel::Channel::connect(std::path::Path::new("/tmp/louiselm-capability.sock"))
                    .ok();
        }
        // A revoked capability (for example after a broker restart) refuses
        // delivery; report it and stay alive instead of ending the Session.
        let Some(connected) = channel
            .as_ref()
            .filter(|connected| connected.send(&bytes).is_ok())
        else {
            channel = None;
            output.write_all(b"\x15delivery-refused\n")?;
            output.flush()?;
            continue;
        };
        let Ok(reply) = connected.receive() else {
            // Sent but unanswered: the outcome is unknown and is never retried.
            channel = None;
            output.write_all(b"\x15delivery-uncertain\n")?;
            output.flush()?;
            continue;
        };
        output.write_all(&[0x1e])?;
        output.write_all(&reply.canonical_bytes())?;
        output.write_all(b"\n")?;
        output.flush()?;
    }
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            // This fixture constructs only normalized protocol/transport errors;
            // no command, output or workspace content is included.
            eprintln!("measured Agent fixture refused: {error}");
            ExitCode::FAILURE
        }
    }
}
