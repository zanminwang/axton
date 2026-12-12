//! The languages the compiler can emit client code for.
use std::fmt;

/// An output language. The CLI writes the files of the selected targets;
/// [`Target::DEFAULT`] is what a compile without `--target` writes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Target {
    TypeScript,
    Dart,
    Swift,
}

impl Target {
    /// Selected when no `--target` is given: the two targets that existed
    /// before targets were selectable, so existing output directories do not change.
    pub const DEFAULT: [Target; 2] = [Target::TypeScript, Target::Dart];

    /// Every target, in the order the CLI lists them.
    pub const ALL: [Target; 3] = [Target::TypeScript, Target::Dart, Target::Swift];

    /// The name accepted by `--target`.
    pub fn name(self) -> &'static str {
        match self {
            Target::TypeScript => "typescript",
            Target::Dart => "dart",
            Target::Swift => "swift",
        }
    }

    /// Parse a `--target` value.
    pub fn parse(name: &str) -> Result<Target, String> {
        Target::ALL
            .into_iter()
            .find(|t| t.name() == name)
            .ok_or_else(|| {
                format!(
                    "unknown target {name}; supported: {}",
                    Target::ALL.map(Target::name).join(", ")
                )
            })
    }
}

impl fmt::Display for Target {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}
