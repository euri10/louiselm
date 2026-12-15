//! Inspection: deterministic, model-free examination of a whole package.
//!
//! Inspection produces two kinds of output. A *fatal* finding means the package
//! cannot be reviewed at all — there is no skill to describe, or a file claims
//! to be text and is not. Everything else is a *mandatory Dossier finding*: a
//! fact a reviewer must be shown before approving, never a verdict about
//! safety. Inspection has no opinion about intent; it reports what is there.
//!
//! The fatal class is deliberately small. Growing it moves judgement out of the
//! reviewer's hands and into a scanner that cannot read prose, which is the
//! failure mode this design exists to avoid.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::{
    canonical::{CanonicalPath, Digest},
    policy::Policy,
    scan::{self, Magic, TextScan},
    store::{Package, StoreError},
};

/// The Inspection schema this build produces.
pub const INSPECTION_SCHEMA: &str = "louiselm.skills.inspection/2";

/// The path every Skill candidate must define its skill in.
pub const SKILL_FILE: &str = "SKILL.md";

/// The one file an Operator profile package holds.
pub const PROFILE_FILE: &str = "PROFILE.md";

/// The frontmatter `type` an Operator profile must declare.
pub const PROFILE_TYPE: &str = "louiselm/operator-profile";

/// Largest Operator profile accepted. It is loaded into every Agent on every
/// turn, so it holds defaults, not knowledge.
pub const MAX_PROFILE_BYTES: usize = 8 * 1024;

/// What a package is, decided from its bytes alone.
///
/// Any package with a root `PROFILE.md` is an Operator profile, valid or not,
/// so a malformed profile cannot pass as a skill and escape the refusals that
/// keep a profile private.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PackageKind {
    /// An on-demand skill defined by `SKILL.md`.
    Skill,
    /// The private, always-on Operator profile defined by `PROFILE.md`.
    OperatorProfile,
}

/// Number of located occurrences shown per finding.
pub const MAX_SAMPLES: usize = 5;

/// Why a package cannot be reviewed at all.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FatalKind {
    /// The package defines no `SKILL.md` at its root.
    SkillFileMissing,
    /// `SKILL.md` has no usable frontmatter, name, or description.
    SkillFileFrontmatter,
    /// A file that is not binary is also not valid UTF-8, so its bytes render
    /// differently depending on who reads them.
    TextNotUtf8,
    /// `PROFILE.md` does not declare `type: louiselm/operator-profile`.
    ProfileType,
    /// The Operator profile exceeds its size cap.
    ProfileTooLarge,
    /// An Operator profile package holds a file other than `PROFILE.md`.
    ProfileExtraFile,
    /// A package defines both a skill and an Operator profile.
    PackageKindAmbiguous,
    /// An always-on profile references a credential or credential store.
    ProfileCredential,
}

/// A reason the package is not reviewable.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct FatalFinding {
    /// Which fatal condition was met.
    pub kind: FatalKind,
    /// The file responsible, when one file is.
    pub path: Option<String>,
    /// Escaped, reviewer-facing explanation.
    pub message: String,
}

/// The kind of fact a finding reports.
///
/// The discriminants are part of the stable order findings are emitted in, so
/// new kinds are appended rather than inserted.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u8)]
pub enum FindingKind {
    /// Hidden, bidirectional, tag, or private-use code points.
    UnicodeHidden = 0,
    /// Code points that imitate an ASCII character.
    UnicodeConfusable = 1,
    /// A control character that can act on a terminal.
    ControlSequence = 2,
    /// A URL.
    Url = 3,
    /// A reference to a credential, key, or credential store.
    CredentialReference = 4,
    /// An encoded payload or a decoder that would expand one.
    EncodedPayload = 5,
    /// Code or commands that reach the network.
    NetworkImport = 6,
    /// Code or commands that start a process or evaluate code.
    ProcessImport = 7,
    /// SVG content that does something rather than draw.
    SvgBehavior = 8,
    /// A file whose extension declares compiled or archived content.
    DeclaredBinary = 9,
    /// A file whose content is binary while its name does not say so.
    UndeclaredBinary = 10,
    /// A file carrying the executable bit.
    Executable = 11,
    /// An image.
    Image = 12,
    /// Content that contradicts the type its name declares.
    ContentTypeMismatch = 13,
    /// A file too large for the policy's scan budget, examined in part only.
    TruncatedScan = 14,
}

impl FindingKind {
    /// Returns the identifier used in finding ids and robot output.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::UnicodeHidden => "unicode_hidden",
            Self::UnicodeConfusable => "unicode_confusable",
            Self::ControlSequence => "control_sequence",
            Self::Url => "url",
            Self::CredentialReference => "credential_reference",
            Self::EncodedPayload => "encoded_payload",
            Self::NetworkImport => "network_import",
            Self::ProcessImport => "process_import",
            Self::SvgBehavior => "svg_behavior",
            Self::DeclaredBinary => "declared_binary",
            Self::UndeclaredBinary => "undeclared_binary",
            Self::Executable => "executable",
            Self::Image => "image",
            Self::ContentTypeMismatch => "content_type_mismatch",
            Self::TruncatedScan => "truncated_scan",
        }
    }

    /// Returns the sentence shown above a finding's occurrences.
    #[must_use]
    pub fn message(self) -> &'static str {
        match self {
            Self::UnicodeHidden => {
                "Hidden or directional code points that do not render as themselves."
            }
            Self::UnicodeConfusable => "Code points that imitate ASCII characters.",
            Self::ControlSequence => "Control characters that can act on a terminal.",
            Self::Url => "Network locations named in the content.",
            Self::CredentialReference => "References to credentials or credential stores.",
            Self::EncodedPayload => "Encoded content, or a decoder that would expand it.",
            Self::NetworkImport => "Code or commands that reach the network.",
            Self::ProcessImport => "Code or commands that start a process or evaluate code.",
            Self::SvgBehavior => "SVG content that acts rather than draws.",
            Self::DeclaredBinary => "Compiled or archived content, declared by its name.",
            Self::UndeclaredBinary => "Binary content under a name that does not declare it.",
            Self::Executable => "Files carrying the executable bit.",
            Self::Image => "Image content rendered from these bytes.",
            Self::ContentTypeMismatch => "Content that contradicts the type its name declares.",
            Self::TruncatedScan => "The scan budget stopped short of the whole file.",
        }
    }
}

impl From<crate::scan::Match> for Occurrence {
    fn from(found: crate::scan::Match) -> Self {
        Self {
            byte_offset: found.byte_offset,
            line: found.line,
            evidence: found.evidence,
            detail: found.detail,
        }
    }
}

/// One located occurrence inside a finding.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Occurrence {
    /// Byte offset from the start of the file.
    pub byte_offset: u64,
    /// One-based line number, or zero for content that has no lines.
    pub line: u64,
    /// Escaped snippet showing the occurrence in context.
    pub evidence: String,
    /// Escaped short fact: a class name, a format, an imitated character.
    pub detail: String,
}

/// One fact about one file that a reviewer must be shown.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Finding {
    /// Stable identifier, derived from the package digest, kind, and path.
    pub id: String,
    /// What kind of fact this is.
    pub kind: FindingKind,
    /// Package-relative path the fact belongs to.
    pub path: String,
    /// How many occurrences were found, including those not sampled.
    pub occurrences: u64,
    /// Up to [`MAX_SAMPLES`] located occurrences.
    pub samples: Vec<Occurrence>,
    /// Reviewer-facing sentence for the kind.
    pub message: String,
}

/// How a file's bytes were classified.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ContentKind {
    /// Valid UTF-8 with no NUL bytes.
    Text,
    /// SVG markup, which is text that a renderer may execute.
    Svg,
    /// Image content.
    Image,
    /// Anything else.
    Binary,
}

/// What Inspection observed about one packaged file.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct FileFacts {
    /// Package-relative path.
    pub path: String,
    /// Content length in bytes.
    pub size: u64,
    /// Whether the file carries the executable bit.
    pub executable: bool,
    /// How the bytes were classified.
    pub kind: ContentKind,
    /// Format recognized from the leading bytes, when one was.
    pub magic: Option<String>,
}

impl PackageKind {
    /// Decides a package's kind from its manifest: a root `PROFILE.md` makes
    /// it the Operator profile, valid or not.
    #[must_use]
    pub fn of(manifest: &crate::manifest::Manifest) -> Self {
        if manifest.entry(PROFILE_FILE).is_some() {
            Self::OperatorProfile
        } else {
            Self::Skill
        }
    }
}

/// The complete deterministic examination of one package.
#[derive(Clone, Debug, Serialize)]
pub struct Inspection {
    /// Schema identifier.
    pub schema: String,
    /// Package the Inspection describes.
    pub package_digest: String,
    /// Whether the package is a skill or the Operator profile.
    pub package_kind: PackageKind,
    /// Version of the policy applied.
    pub policy_version: String,
    /// Content address of the exact policy bytes applied.
    pub policy_digest: String,
    /// Version of the Unicode profile applied.
    pub unicode_profile_version: String,
    /// Skill name read from frontmatter, when the package has a usable one.
    pub skill_name: Option<String>,
    /// Skill description read from frontmatter, when it has one.
    pub skill_description: Option<String>,
    /// Reasons the package cannot be reviewed; empty when it can.
    pub fatal: Vec<FatalFinding>,
    /// Mandatory Dossier findings, ordered by path then kind.
    pub findings: Vec<Finding>,
    /// Per-file facts, ordered by path.
    pub files: Vec<FileFacts>,
}

impl Inspection {
    /// Inspects every byte of `package` under `policy`.
    ///
    /// # Errors
    /// Returns a package-read error if a manifest entry cannot be inspected. Detected policy violations are findings in the returned Inspection.
    pub fn run(package: &Package, policy: &Policy) -> Result<Self, StoreError> {
        let package_kind = PackageKind::of(&package.manifest);
        let mut inspection = Self {
            schema: INSPECTION_SCHEMA.to_owned(),
            package_digest: package.digest.to_string(),
            package_kind,
            policy_version: policy.document().version.clone(),
            policy_digest: policy.digest().to_string(),
            unicode_profile_version: policy.document().unicode.profile_version.clone(),
            skill_name: None,
            skill_description: None,
            fatal: Vec::new(),
            findings: Vec::new(),
            files: Vec::new(),
        };

        if package_kind == PackageKind::OperatorProfile {
            inspection.fatal.extend(profile_shape(package));
        } else if package.manifest.entry(SKILL_FILE).is_none() {
            inspection.fatal.push(FatalFinding {
                kind: FatalKind::SkillFileMissing,
                path: None,
                message: format!("the package defines no {SKILL_FILE} at its root"),
            });
        }

        for entry in &package.manifest.entries {
            let bytes = package.read(&entry.path)?;
            let mut collector = Collector::new(&package.digest, &entry.path);
            let facts = classify(&entry.path, &bytes, entry.executable, policy);

            if entry.executable {
                collector.add(
                    FindingKind::Executable,
                    vec![located_file(&facts, "executable bit set")],
                );
            }
            file_type_findings(&facts, policy, &mut collector);

            match facts.kind {
                ContentKind::Text | ContentKind::Svg => match std::str::from_utf8(&bytes) {
                    Ok(text) => {
                        let is_svg = facts.kind == ContentKind::Svg;
                        scan_text(text, policy, is_svg, &mut collector);
                        inspection.definition_file(&entry.path, Some(text));
                    }
                    Err(error) => inspection.fatal.push(FatalFinding {
                        kind: FatalKind::TextNotUtf8,
                        path: Some(entry.path.clone()),
                        message: format!(
                            "content is neither binary nor valid UTF-8 (at byte {})",
                            error.valid_up_to()
                        ),
                    }),
                },
                ContentKind::Image | ContentKind::Binary => {
                    inspection.definition_file(&entry.path, None);
                }
            }

            inspection.findings.extend(collector.finish());
            inspection.files.push(facts);
        }

        inspection
            .findings
            .sort_by(|left, right| (&left.path, left.kind).cmp(&(&right.path, right.kind)));
        if package_kind == PackageKind::OperatorProfile
            && let Some(finding) = inspection
                .findings
                .iter()
                .find(|finding| finding.kind == FindingKind::CredentialReference)
        {
            inspection.fatal.push(FatalFinding {
                kind: FatalKind::ProfileCredential,
                path: Some(finding.path.clone()),
                message: "an always-on Operator profile may not reference credentials or credential stores".to_owned(),
            });
        }
        Ok(inspection)
    }

    /// Checks `SKILL.md` or `PROFILE.md`, given its text or `None` when the
    /// file is not text. Any other path is ignored.
    fn definition_file(&mut self, path: &str, text: Option<&str>) {
        let (kind, result) = match path {
            PROFILE_FILE => (
                FatalKind::ProfileType,
                text.map_or_else(|| Err(format!("{PROFILE_FILE} is not text")), profile_type),
            ),
            SKILL_FILE => (
                FatalKind::SkillFileFrontmatter,
                text.map_or_else(
                    || Err(format!("{SKILL_FILE} is not text")),
                    |text| {
                        frontmatter(text).map(|(name, description)| {
                            self.skill_name = Some(scan::escape(&name));
                            self.skill_description = Some(scan::escape(&description));
                        })
                    },
                ),
            ),
            _ => return,
        };
        if let Err(message) = result {
            self.fatal.push(FatalFinding {
                kind,
                path: Some(path.to_owned()),
                message,
            });
        }
    }

    /// Reports whether the package is reviewable at all.
    #[must_use]
    pub fn is_fatal(&self) -> bool {
        !self.fatal.is_empty()
    }

    /// Returns the facts recorded for one path.
    #[must_use]
    pub fn file(&self, path: &str) -> Option<&FileFacts> {
        self.files.iter().find(|facts| facts.path == path)
    }

    /// Returns every executable path, in package order.
    #[must_use]
    pub fn executables(&self) -> Vec<&str> {
        self.files
            .iter()
            .filter(|facts| facts.executable)
            .map(|facts| facts.path.as_str())
            .collect()
    }

    /// Counts findings of one kind across the package.
    #[must_use]
    pub fn count(&self, kind: FindingKind) -> u64 {
        self.findings
            .iter()
            .filter(|finding| finding.kind == kind)
            .map(|finding| finding.occurrences)
            .sum()
    }

    /// Summarizes finding counts by kind, for the Dossier header.
    #[must_use]
    pub fn counts_by_kind(&self) -> BTreeMap<&'static str, u64> {
        let mut counts = BTreeMap::new();
        for finding in &self.findings {
            *counts.entry(finding.kind.name()).or_insert(0) += finding.occurrences;
        }
        counts
    }
}

struct Collector {
    package_digest: Digest,
    path: String,
    findings: Vec<Finding>,
}

impl Collector {
    fn new(package_digest: &Digest, path: &str) -> Self {
        Self {
            package_digest: package_digest.clone(),
            path: path.to_owned(),
            findings: Vec::new(),
        }
    }

    fn add<I>(&mut self, kind: FindingKind, occurrences: I)
    where
        I: IntoIterator,
        I::Item: Into<Occurrence>,
    {
        let occurrences = occurrences
            .into_iter()
            .map(Into::into)
            .collect::<Vec<Occurrence>>();
        if occurrences.is_empty() {
            return;
        }
        let id = Digest::of(
            format!(
                "{}|{}|{}",
                self.package_digest.hex(),
                kind.name(),
                self.path
            )
            .as_bytes(),
        );
        self.findings.push(Finding {
            id: id.short(16).to_owned(),
            kind,
            path: self.path.clone(),
            occurrences: occurrences.len() as u64,
            samples: occurrences.into_iter().take(MAX_SAMPLES).collect(),
            message: kind.message().to_owned(),
        });
    }

    fn finish(self) -> Vec<Finding> {
        self.findings
    }
}

fn classify(path: &str, bytes: &[u8], executable: bool, policy: &Policy) -> FileFacts {
    let extension = CanonicalPath::parse(path, true)
        .ok()
        .and_then(|canonical| canonical.extension());
    let magic = scan::magic_of(bytes);
    let kind = if scan::looks_like_svg(bytes) {
        ContentKind::Svg
    } else if magic.is_some_and(Magic::is_image) {
        ContentKind::Image
    } else if magic.is_some() || scan::contains_nul(bytes) {
        ContentKind::Binary
    } else if extension
        .as_deref()
        .is_some_and(|extension| policy.is_image_extension(extension))
        && !bytes.is_empty()
    {
        ContentKind::Image
    } else {
        ContentKind::Text
    };
    FileFacts {
        path: path.to_owned(),
        size: bytes.len() as u64,
        executable,
        kind,
        magic: magic.map(|magic| magic.name().to_owned()),
    }
}

fn file_type_findings(facts: &FileFacts, policy: &Policy, collector: &mut Collector) {
    let extension = CanonicalPath::parse(&facts.path, true)
        .ok()
        .and_then(|canonical| canonical.extension());
    let declares_binary = extension
        .as_deref()
        .is_some_and(|extension| policy.is_declared_binary_extension(extension));
    let declares_image = extension
        .as_deref()
        .is_some_and(|extension| policy.is_image_extension(extension));

    if declares_binary {
        collector.add(
            FindingKind::DeclaredBinary,
            vec![located_file(
                facts,
                &format!(
                    "declared by extension, content is {}",
                    facts
                        .magic
                        .clone()
                        .unwrap_or_else(|| "unrecognized".to_owned()),
                ),
            )],
        );
    }

    // A name that declares a type is a claim. Only a recognized format can
    // contradict it: unrecognized bytes under an image name are reported as
    // undeclared binary content instead, which says what is actually known.
    if declares_image
        && let Some(magic) = &facts.magic
        && !matches!(magic.as_str(), "png" | "jpeg" | "gif" | "webp" | "bmp")
    {
        collector.add(
            FindingKind::ContentTypeMismatch,
            vec![located_file(
                facts,
                &format!("name declares an image, content is {magic}"),
            )],
        );
    }

    match facts.kind {
        ContentKind::Image => collector.add(
            FindingKind::Image,
            vec![located_file(
                facts,
                &format!(
                    "image content ({})",
                    facts
                        .magic
                        .clone()
                        .unwrap_or_else(|| "declared by name".to_owned()),
                ),
            )],
        ),
        ContentKind::Binary if !declares_binary => collector.add(
            FindingKind::UndeclaredBinary,
            vec![located_file(
                facts,
                &format!(
                    "binary content ({}) under a name that does not declare it",
                    facts
                        .magic
                        .clone()
                        .unwrap_or_else(|| "no known format".to_owned()),
                ),
            )],
        ),
        _ => {}
    }
}

fn located_file(facts: &FileFacts, detail: &str) -> Occurrence {
    Occurrence {
        byte_offset: 0,
        line: 0,
        evidence: scan::escape(&facts.path),
        detail: scan::escape(detail),
    }
}

fn scan_text(text: &str, policy: &Policy, is_svg: bool, collector: &mut Collector) {
    let document = policy.document();
    let scan = TextScan::new(text, document.limits.max_text_scan_bytes);
    let region = scan.region();

    if scan.truncated {
        collector.add(
            FindingKind::TruncatedScan,
            vec![Occurrence {
                byte_offset: scan.scanned_bytes,
                line: scan.line_of(scan.scanned_bytes),
                evidence: String::new(),
                detail: format!(
                    "scanned the first {} of {} bytes",
                    scan.scanned_bytes,
                    text.len()
                ),
            }],
        );
    }

    collector.add(
        FindingKind::UnicodeHidden,
        scan::hidden_characters(region, policy)
            .into_iter()
            .map(|(offset, character, class)| {
                let mut occurrence = scan.located(offset, &class);
                occurrence.detail = class;
                occurrence.evidence =
                    format!("{} (U+{:04X})", occurrence.evidence, character as u32);
                occurrence
            })
            .collect::<Vec<_>>(),
    );
    collector.add(
        FindingKind::UnicodeConfusable,
        scan::confusable_characters(region, policy)
            .into_iter()
            .map(|(offset, character, target)| {
                let mut occurrence = scan.located(offset, &target.to_string());
                occurrence.evidence = format!(
                    "{} (U+{:04X} imitates '{}')",
                    occurrence.evidence, character as u32, target
                );
                occurrence
            })
            .collect::<Vec<_>>(),
    );
    collector.add(
        FindingKind::ControlSequence,
        scan::control_characters(region)
            .into_iter()
            .map(|(offset, character)| {
                let mut occurrence = scan.located(offset, "control character");
                occurrence.evidence =
                    format!("{} (\\u{{{:x}}})", occurrence.evidence, character as u32);
                occurrence
            })
            .collect::<Vec<_>>(),
    );
    collector.add(FindingKind::Url, scan.find_urls(&document.url_schemes));
    collector.add(
        FindingKind::CredentialReference,
        scan.find_any(&document.credential_markers),
    );
    collector.add(
        FindingKind::NetworkImport,
        scan.find_any(&document.network_imports),
    );
    collector.add(
        FindingKind::ProcessImport,
        scan.find_any(&document.process_imports),
    );

    let mut payloads = scan.find_any(&document.encoded_payload.decoder_markers);
    payloads.extend(scan.find_runs(
        document.encoded_payload.min_base64_run,
        scan::is_base64_byte,
        "base64 run",
    ));
    payloads.extend(scan.find_runs(
        document.encoded_payload.min_hex_run,
        scan::is_hex_byte,
        "hexadecimal run",
    ));
    payloads.sort_by_key(|found| found.byte_offset);
    collector.add(FindingKind::EncodedPayload, payloads);

    if is_svg {
        collector.add(
            FindingKind::SvgBehavior,
            scan.find_any(&document.svg_behavior),
        );
    }
}

// Skill frontmatter is extensible: only these fields affect Inspection.
// Values retain YAML types so numbers/bools cannot masquerade as strings.
#[derive(Deserialize)]
struct SkillMetadata {
    name: Option<serde_json::Value>,
    description: Option<serde_json::Value>,
}

fn frontmatter_block<'a>(text: &'a str, file: &str) -> Result<&'a str, String> {
    let Some((opening, body)) = text.split_once('\n') else {
        return Err(format!(
            "{file} does not open with a `---` frontmatter block"
        ));
    };
    if opening.trim_end_matches('\r') != "---" {
        return Err(format!(
            "{file} does not open with a `---` frontmatter block"
        ));
    }
    let end: usize = body
        .split_inclusive('\n')
        .take_while(|line| line.trim_end_matches(['\r', '\n']) != "---")
        .map(str::len)
        .sum();
    if end == body.len() {
        return Err(format!("{file} frontmatter is never closed"));
    }
    Ok(&body[..end])
}

fn parse_frontmatter<T: serde::de::DeserializeOwned>(block: &str, file: &str) -> Result<T, String> {
    // Default budgets bound nesting and alias replay; duplicate keys are errors.
    // Includes and property interpolation are not compiled into this dependency.
    let options = serde_saphyr::options! { strict_booleans: true, with_snippet: false };
    serde_saphyr::from_str_with_options(block, options).map_err(|error| {
        format!(
            "{file} frontmatter is invalid YAML: {}",
            scan::escape(&error.to_string())
        )
    })
}

// Profile frontmatter is extensible (OKF-style title, description, tags):
// only `type` affects Inspection.
#[derive(Deserialize)]
struct ProfileMetadata {
    #[serde(rename = "type")]
    kind: Option<serde_json::Value>,
}

pub(crate) fn profile_type(text: &str) -> Result<(), String> {
    let fields: ProfileMetadata =
        parse_frontmatter(frontmatter_block(text, PROFILE_FILE)?, PROFILE_FILE)?;
    match fields.kind.as_ref().and_then(serde_json::Value::as_str) {
        Some(PROFILE_TYPE) => Ok(()),
        _ => Err(format!(
            "{PROFILE_FILE} frontmatter must declare type: {PROFILE_TYPE}"
        )),
    }
}

/// Publication refuses profile declarations even when the file is misnamed.
pub(crate) fn contains_operator_profile(package: &Package) -> Result<bool, StoreError> {
    for entry in &package.manifest.entries {
        if entry.path.rsplit('/').next() == Some(PROFILE_FILE) {
            return Ok(true);
        }
        let bytes = package.read(&entry.path)?;
        if let Ok(text) = std::str::from_utf8(&bytes)
            && profile_type(text).is_ok()
        {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Shape rules for an Operator profile package: one small `PROFILE.md` only.
fn profile_shape(package: &Package) -> Vec<FatalFinding> {
    let mut fatal = Vec::new();
    for entry in &package.manifest.entries {
        if entry.path == PROFILE_FILE {
            if usize::try_from(entry.size).map_or(true, |size| size > MAX_PROFILE_BYTES) {
                fatal.push(FatalFinding {
                    kind: FatalKind::ProfileTooLarge,
                    path: Some(entry.path.clone()),
                    message: format!(
                        "{PROFILE_FILE} is {} bytes; an always-on profile may hold at most {MAX_PROFILE_BYTES}",
                        entry.size
                    ),
                });
            }
        } else if entry.path == SKILL_FILE {
            fatal.push(FatalFinding {
                kind: FatalKind::PackageKindAmbiguous,
                path: Some(entry.path.clone()),
                message: format!(
                    "a package defines either a skill ({SKILL_FILE}) or the Operator profile ({PROFILE_FILE}), never both"
                ),
            });
        } else {
            fatal.push(FatalFinding {
                kind: FatalKind::ProfileExtraFile,
                path: Some(entry.path.clone()),
                message: format!("an Operator profile package holds only {PROFILE_FILE}"),
            });
        }
    }
    fatal
}

fn frontmatter(text: &str) -> Result<(String, String), String> {
    let fields: SkillMetadata =
        parse_frontmatter(frontmatter_block(text, SKILL_FILE)?, SKILL_FILE)?;
    let name = fields
        .name
        .as_ref()
        .and_then(serde_json::Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| format!("{SKILL_FILE} frontmatter name must be a nonempty YAML string"))?;
    let description = fields
        .description
        .as_ref()
        .and_then(serde_json::Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| {
            format!("{SKILL_FILE} frontmatter description must be a nonempty YAML string")
        })?;
    Ok((name.to_owned(), description.to_owned()))
}
