//! Hash the committed prefix before decoding a suffix. Only complete JSONL
//! records participate in a checkpoint, so a torn last record is retried.
use crate::{
    error::{Failure, Result},
    model::lower_hex,
    sources::Source,
};
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::{BufReader, Read, Seek, SeekFrom, Take},
};

#[derive(Default)]
pub(super) struct Position {
    pub digest: String,
    pub bytes: u64,
    pub lines: u64,
}

pub(super) struct Log {
    file: File,
    modified: std::time::SystemTime,
    pub start: Position,
    pub end: Position,
    pub incomplete: bool,
    pub reason: &'static str,
}

impl Log {
    pub fn open(
        s: &Source,
        previous: Option<Position>,
        force: Option<&'static str>,
    ) -> Result<Self> {
        let mut file = File::open(&s.path)?;
        let metadata = file.metadata()?;
        let len = metadata.len();
        let document = s.format == "gemini" && s.path.extension().is_some_and(|e| e == "json");
        let mut hash = Sha256::new();
        let mut buffer = [0; 16384];
        let mut start = Position::default();
        let mut reason = force.unwrap_or("new");
        if force.is_none()
            && let Some(old) = previous
        {
            if len < old.bytes {
                reason = "truncated";
            } else {
                hash = prefix_hash(&mut file, old.bytes, &mut buffer)?;
                if lower_hex(&hash.clone().finalize()) != old.digest {
                    reason = "prefix_mismatch";
                } else if document && len != old.bytes {
                    reason = "document_changed";
                } else {
                    start = old;
                    reason = "appended";
                }
            }
        }
        if reason != "appended" {
            file.rewind()?;
            hash = Sha256::new();
        }
        let mut end = Position {
            bytes: start.bytes,
            lines: start.lines,
            ..Position::default()
        };
        let mut offset = start.bytes;
        let mut complete = hash.clone();
        while offset < len {
            let count = (&mut file).take(len - offset).read(&mut buffer)?;
            if count == 0 {
                return Err(Failure::storage("Source truncated during refresh"));
            }
            let bytes = &buffer[..count];
            if let Some(last) = bytes.iter().rposition(|b| *b == b'\n') {
                #[expect(
                    clippy::naive_bytecount,
                    reason = "Count delimiters during the existing bounded hash pass without another dependency"
                )]
                let lines = bytes.iter().filter(|&&b| b == b'\n').count() as u64;
                end.lines += lines;
                end.bytes = offset + last as u64 + 1;
                hash.update(&bytes[..=last]);
                complete = hash.clone();
                hash.update(&bytes[last + 1..]);
            } else {
                hash.update(bytes);
            }
            offset += count as u64;
        }
        if document {
            end.bytes = len;
            complete = hash;
        }
        end.digest = lower_hex(&complete.finalize());
        Ok(Self {
            file,
            modified: metadata.modified()?,
            start,
            incomplete: end.bytes < len,
            end,
            reason,
        })
    }

    // If a writer raced decoding, only publish when the decoded prefix
    // still matches the checkpoint. Growth beyond the snapshot can wait.
    pub fn verify(&mut self) -> Result<()> {
        if self.file.metadata()?.modified()? != self.modified {
            self.file.rewind()?;
            let hash = prefix_hash(&mut self.file, self.end.bytes, &mut [0; 16384])?;
            if lower_hex(&hash.finalize()) != self.end.digest {
                return Err(Failure::storage("Source changed during decoding"));
            }
        }
        Ok(())
    }

    pub fn range(&mut self, start: u64, end: u64) -> Result<BufReader<Take<&mut File>>> {
        self.file.seek(SeekFrom::Start(start))?;
        Ok(BufReader::new((&mut self.file).take(end - start)))
    }

    pub fn suffix(&mut self) -> Result<BufReader<Take<&mut File>>> {
        self.range(self.start.bytes, self.end.bytes)
    }
}

fn prefix_hash(file: &mut File, bytes: u64, buffer: &mut [u8]) -> Result<Sha256> {
    let mut hash = Sha256::new();
    let mut prefix = file.take(bytes);
    while prefix.limit() > 0 {
        let count = prefix.read(buffer)?;
        if count == 0 {
            return Err(Failure::storage("Source changed during prefix check"));
        }
        hash.update(&buffer[..count]);
    }
    Ok(hash)
}
