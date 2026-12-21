//! Resolve only the caller's own launch. Never inspect a focused chat.
use crate::error::{Failure, Result};
use std::{env, process::Command};

pub(super) fn caller() -> Result<Option<String>> {
    let id = env::var("CODEX_SESSION_ID")
        .ok()
        .or_else(|| env::var("CLAUDE_CODE_SESSION_ID").ok());
    let handle = env::var("LOUISELM_SESSION_HANDLE").ok();
    let Some(socket) = env::var_os("NVIM") else {
        return Ok(id);
    };
    let (method, value) = if let Some(id) = id {
        ("identity", id)
    } else if let Some(h) = handle {
        if h.len() != 32 || !h.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(Failure::storage("Invalid Session handle"));
        }
        ("identity_from_handle", h)
    } else {
        return Ok(None);
    };
    if value.is_empty()
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err(Failure::storage("Invalid Session identity"));
    }
    let expr = format!(
        r#"luaeval("(function() local id = require(\"louiselm.session\").{method}(_A) return id or \"\" end)()", "{value}")"#
    );
    let result = Command::new("timeout")
        .args([
            "-k",
            "2s",
            "10s",
            "nvim",
            "--headless",
            "-i",
            "NONE",
            "--server",
        ])
        .arg(socket)
        .args(["--remote-expr", &expr])
        .output()?;
    if result.status.success()
        && let Ok(actor) = std::str::from_utf8(&result.stdout)
        && let Some((_, session)) = actor.trim().split_once('/')
        && !session.is_empty()
        && (method == "identity_from_handle" || session == value)
    {
        return Ok(Some(session.into()));
    }
    Err(Failure::storage(
        "Cannot verify caller Session. Retry or use --include-self",
    ))
}
