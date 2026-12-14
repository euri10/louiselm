//! Private roots for fixtures that bind nested Unix sockets.

use std::{fs::Permissions, os::unix::fs::PermissionsExt};

pub(crate) fn root() -> std::io::Result<tempfile::TempDir> {
    // Leave room for the full socket name even when TMPDIR exceeds sun_path.
    tempfile::Builder::new()
        .permissions(Permissions::from_mode(0o700))
        .tempdir_in("/tmp")
}
