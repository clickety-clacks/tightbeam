//! What a launch may grant when the agent has already had its hands on the host.
//!
//! An agent can replace anything inside a folder it may write, so a link found
//! there is its own and is never followed: it would grant whatever it names. A
//! path inside such a folder needs no entry anyway, because the folder has one.
//! Links outside every writable folder are the user's, and work.

use std::collections::VecDeque;
use std::ffi::OsString;
use std::io;
use std::path::{Component, Path, PathBuf};

/// More links than any real path has; the kernel's own limit.
const MAXIMUM_LINKS: usize = 40;

pub struct Walk {
    /// Where the path really is.
    pub real: PathBuf,
    /// The real folders of the links followed on the way.
    links: Vec<PathBuf>,
    /// Every real folder a name was looked up in.
    folders: Vec<PathBuf>,
}

pub fn walk(path: &Path) -> io::Result<Walk> {
    let mut walk = Walk {
        real: PathBuf::from("/"),
        links: Vec::new(),
        folders: Vec::new(),
    };
    let mut names: VecDeque<OsString> = names(path).collect();
    while let Some(name) = names.pop_front() {
        if name == ".." {
            walk.real.pop();
            continue;
        }
        let next = walk.real.join(&name);
        let entry = next.symlink_metadata()?;
        walk.folders.push(walk.real.clone());
        if !entry.file_type().is_symlink() {
            walk.real = next;
            continue;
        }
        if walk.links.len() == MAXIMUM_LINKS {
            return Err(io::Error::other("too many links"));
        }
        walk.links.push(walk.real.clone());
        let target = next.read_link()?;
        if target.is_absolute() {
            walk.real = PathBuf::from("/");
        }
        for name in self::names(&target).rev().collect::<Vec<_>>() {
            names.push_front(name);
        }
    }
    Ok(walk)
}

fn names(path: &Path) -> impl DoubleEndedIterator<Item = OsString> {
    path.components().filter_map(|part| match part {
        Component::Normal(name) => Some(name.to_owned()),
        Component::ParentDir => Some("..".into()),
        _ => None,
    })
}

/// The folders and files an agent may write, none reached through its own links.
pub struct Writable {
    roots: Vec<(PathBuf, PathBuf)>,
}

impl Writable {
    /// `own` are the session's folders, which must be usable. `granted` are the
    /// archetype's; those that lead through an agent's link are returned.
    pub fn settle(
        own: Vec<PathBuf>,
        granted: Vec<PathBuf>,
    ) -> Result<(Self, Vec<PathBuf>), String> {
        let required = own.len();
        let mut candidates = Vec::new();
        for path in own.into_iter().chain(granted) {
            let walk = walk(&path).map_err(|error| format!("{}: {error}", path.display()))?;
            candidates.push((path, walk));
        }

        let planted = planted(&candidates);
        if let Some((path, _)) = candidates[..required]
            .iter()
            .zip(&planted)
            .find_map(|(candidate, planted)| planted.then_some(candidate))
        {
            return Err(format!(
                "{} leads through a link in a folder the agent can write",
                path.display()
            ));
        }

        let mut roots: Vec<(PathBuf, PathBuf)> = Vec::new();
        let mut refused = Vec::new();
        for (index, ((path, walk), planted)) in candidates.into_iter().zip(planted).enumerate() {
            if planted {
                refused.push(path);
            } else if index < required || !within(&walk.real, &roots) {
                // A wider grant makes narrower ones redundant.
                if index >= required {
                    let narrower = |real: &PathBuf| real.starts_with(&walk.real);
                    let mut position = 0;
                    roots.retain(|(_, real)| {
                        position += 1;
                        position <= required || !narrower(real)
                    });
                }
                roots.push((path, walk.real));
            }
        }
        Ok((Self { roots }, refused))
    }

    pub fn entries(&self) -> Vec<PathBuf> {
        both(self.roots.iter().cloned())
    }

    /// The entries a readable path needs: none inside a writable folder, which
    /// covers it. An error is a path that leads through an agent's link.
    pub fn readable(&self, path: &Path) -> Result<Vec<PathBuf>, ()> {
        let Ok(walk) = walk(path) else {
            return Ok(Vec::new());
        };
        if walk.links.iter().any(|folder| within(folder, &self.roots)) {
            return Err(());
        }
        if walk
            .folders
            .iter()
            .any(|folder| within(folder, &self.roots))
        {
            return Ok(Vec::new());
        }
        Ok(both([(path.to_owned(), walk.real)].into_iter()))
    }
}

fn within(path: &Path, roots: &[(PathBuf, PathBuf)]) -> bool {
    roots.iter().any(|(_, real)| path.starts_with(real))
}

/// The name given and, when a link leads elsewhere, where it really is: the
/// sandbox has to show both.
fn both(paths: impl Iterator<Item = (PathBuf, PathBuf)>) -> Vec<PathBuf> {
    let mut entries = Vec::new();
    for (path, real) in paths {
        for entry in [path, real] {
            if !entries.contains(&entry) {
                entries.push(entry);
            }
        }
    }
    entries
}

/// Which candidates follow a link that lies inside another one. Those reached
/// without any link are certain, and judge the rest; the rest judge each other.
fn planted(candidates: &[(PathBuf, Walk)]) -> Vec<bool> {
    let mut planted: Vec<bool> = candidates
        .iter()
        .map(|(_, walk)| {
            candidates.iter().any(|(_, other)| {
                other.links.is_empty()
                    && walk
                        .links
                        .iter()
                        .any(|folder| folder.starts_with(&other.real))
            })
        })
        .collect();
    let certain = planted.clone();
    for (index, (_, walk)) in candidates.iter().enumerate() {
        planted[index] |= candidates.iter().enumerate().any(|(other, (_, root))| {
            other != index
                && !certain[other]
                && walk
                    .links
                    .iter()
                    .any(|folder| folder.starts_with(&root.real))
        });
    }
    planted
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn a_link_inside_a_writable_folder_is_never_followed() {
        let base = std::env::temp_dir().join(format!("sandbox-paths-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        for folder in ["work", "tmp", "secret/deep", "product/src", "data"] {
            std::fs::create_dir_all(base.join(folder)).unwrap();
        }
        let base = base.canonicalize().unwrap();
        let at = |name: &str| base.join(name);
        // The agent's: one directly, one through a real folder, one a parent.
        symlink(at("secret"), at("work/out")).unwrap();
        symlink("/", at("product/src/root")).unwrap();
        // The user's.
        symlink(at("data"), at("mine")).unwrap();

        let (writable, refused) = Writable::settle(
            vec![at("work"), at("tmp")],
            vec![
                at("product"),
                at("work/out"),
                at("product/src/root"),
                at("mine"),
                at("product/src"),
            ],
        )
        .unwrap();
        assert_eq!(refused, [at("work/out"), at("product/src/root")]);
        assert_eq!(
            writable.entries(),
            [at("work"), at("tmp"), at("product"), at("mine"), at("data")]
        );
        assert_eq!(writable.readable(&at("work/out/deep")), Err(()));
        assert_eq!(writable.readable(&at("product/src")), Ok(vec![]));
        assert_eq!(writable.readable(&at("secret")), Ok(vec![at("secret")]));

        // A folder of the session's own may not be a link either.
        std::fs::remove_dir(at("tmp")).unwrap();
        symlink(at("secret"), at("work/tmp")).unwrap();
        assert!(Writable::settle(vec![at("work"), at("work/tmp")], vec![]).is_err());
        std::fs::remove_dir_all(&base).unwrap();
    }
}
