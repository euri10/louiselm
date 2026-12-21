//! One boundary for all transcript formats, including tool arguments and results.
use crate::error::{Failure, Result};
use regex::Regex;

pub(super) const VERSION: i64 = 1;
const MASK: &str = "[REDACTED]";

pub(super) struct Rules {
    pem: Regex,
    token: Regex,
    assignment: Regex,
}

impl Rules {
    pub fn new() -> Result<Self> {
        fn compile(pattern: &str) -> Result<Regex> {
            Regex::new(pattern).map_err(|error| {
                let mut failure = Failure::storage("Invalid Recall redaction rules");
                failure.cause = Some(Box::new(error));
                failure
            })
        }
        // A later append can finish a streamed block. Mask through EOF until then.
        let pem = compile(
            r"(?is)-----BEGIN (?:[a-z0-9_-]+ )*PRIVATE KEY-----.*?(?:-----END (?:[a-z0-9_-]+ )*PRIVATE KEY-----|\z)",
        )?;
        // A rendered tool input can contain JSON-escaped line breaks.
        let token = compile(
            r#"(?x)
            (?:\b|\\[nrt])(?:sk-|ghp_|AKIA|ASIA)[a-zA-Z0-9_.+/=-]+
          | (?:\b|\\[nrt])(?i:bearer)\s+["']?[^\s"',;<>]+"#,
        )?;
        let assignment = compile(
            r#"(?x)
            (?:\b|\\[nrt])(?: [A-Z_][A-Z0-9_]*\s*=
              | (?i:(?:[a-z_][a-z0-9_]*)?(?:key|password|passwd|secret|token|credential|pwd))
                ["']?\s*[:=] )
            \s*(?:"(?:\\.|[^"\\])*(?:"|\z)|'[^']*(?:'|\z)|[^\s,;]+)
        "#,
        )?;
        Ok(Self {
            pem,
            token,
            assignment,
        })
    }

    pub fn clean(&self, value: &str) -> String {
        // An assignment like PRIVATE_KEY=-----BEGIN ... must not consume
        // the opening marker before the entire block has been removed.
        let blocks = self.pem.replace_all(value, MASK);
        let tokens = self.token.replace_all(&blocks, MASK);
        self.assignment.replace_all(&tokens, MASK).into_owned()
    }
}
