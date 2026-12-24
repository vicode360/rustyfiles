//! File tags (Files' "Tags"): colored labels assigned to paths, persisted as JSON.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TagDef {
    pub id: u32,
    pub name: String,
    /// 0xRRGGBB
    pub color: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Tagged {
    /// Original-case path (keys are lower-cased for case-insensitive lookup).
    pub path: PathBuf,
    pub tags: Vec<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct TagStore {
    pub defs: Vec<TagDef>,
    /// Key: lower-cased absolute path.
    pub items: BTreeMap<String, Tagged>,
    pub next_id: u32,
    /// Set when `load` could not read an existing file (such as a lock or permission error)
    /// so a later `save` does not overwrite the user's tags with an empty store.
    #[serde(skip)]
    unreadable: bool,
}

impl Default for TagStore {
    fn default() -> Self {
        let defaults = [
            ("Kırmızı", 0xFF453A),
            ("Turuncu", 0xFF9F0A),
            ("Sarı", 0xFFD60A),
            ("Yeşil", 0x30D158),
            ("Mavi", 0x0A84FF),
            ("Mor", 0xBF5AF2),
            ("Gri", 0x8E8E93),
        ];
        Self {
            defs: defaults
                .iter()
                .enumerate()
                .map(|(i, (n, c))| TagDef { id: i as u32 + 1, name: n.to_string(), color: *c })
                .collect(),
            items: BTreeMap::new(),
            next_id: defaults.len() as u32 + 1,
            unreadable: false,
        }
    }
}

/// The key an item is kept under: the path identity the rest of the app compares paths by
/// (lower case, backslashes, no verbatim prefix, no trailing separator), so one file reached by
/// two spellings is one item and a delete takes it off every tag it has (issue 2187).
fn key(p: &Path) -> String {
    crate::navtree::norm(p)
}

impl TagStore {
    pub fn def(&self, id: u32) -> Option<&TagDef> {
        self.defs.iter().find(|d| d.id == id)
    }

    /// Creates a tag; returns its id.
    pub fn add(&mut self, name: &str, color: u32) -> u32 {
        let id = self.next_id.max(self.defs.iter().map(|d| d.id + 1).max().unwrap_or(1));
        self.next_id = id + 1;
        self.defs.push(TagDef { id, name: name.trim().to_string(), color });
        id
    }

    pub fn rename(&mut self, id: u32, name: &str) {
        if let Some(d) = self.defs.iter_mut().find(|d| d.id == id) {
            d.name = name.trim().to_string();
        }
    }

    pub fn recolor(&mut self, id: u32, color: u32) {
        if let Some(d) = self.defs.iter_mut().find(|d| d.id == id) {
            d.color = color;
        }
    }

    /// Deletes a tag and takes it off every item.
    pub fn remove(&mut self, id: u32) {
        self.defs.retain(|d| d.id != id);
        for v in self.items.values_mut() {
            v.tags.retain(|t| *t != id);
        }
        self.items.retain(|_, v| !v.tags.is_empty());
    }

    pub fn tags_of(&self, p: &Path) -> &[u32] {
        self.items.get(&key(p)).map(|v| v.tags.as_slice()).unwrap_or(&[])
    }

    pub fn has(&self, p: &Path, id: u32) -> bool {
        self.tags_of(p).contains(&id)
    }

    /// Whether at least one path in `paths` carries a tag.
    pub fn any_tagged(&self, paths: &[PathBuf]) -> bool {
        !self.items.is_empty() && paths.iter().any(|p| !self.tags_of(p).is_empty())
    }

    /// Removes every tag from each path in `paths`, leaving tagged items inside a folder untouched (issue 4904).
    pub fn clear(&mut self, paths: &[PathBuf]) {
        for p in paths {
            self.items.remove(&key(p));
        }
    }

    /// Color (`0xRRGGBB`) of the first defined tag assigned to `p`, if any.
    pub fn first_color(&self, p: &Path) -> Option<u32> {
        if self.items.is_empty() {
            return None;
        }
        self.tags_of(p).iter().find_map(|id| self.def(*id)).map(|d| d.color)
    }

    /// Adds `id` to all paths, or removes it from all when every path already has it.
    pub fn toggle(&mut self, paths: &[PathBuf], id: u32) {
        let all = !paths.is_empty() && paths.iter().all(|p| self.has(p, id));
        for p in paths {
            let k = key(p);
            let v = self.items.entry(k.clone()).or_insert_with(|| Tagged { path: p.clone(), tags: Vec::new() });
            if all {
                v.tags.retain(|t| *t != id);
            } else if !v.tags.contains(&id) {
                v.tags.push(id);
            }
            if v.tags.is_empty() {
                self.items.remove(&k);
            }
        }
    }

    /// The tagged items that lie directly in `dir` (not deeper), without looking at the others: for a list that wants to know what
    /// its tag column will show. `dir` in any letter case, with or without a trailing separator.
    pub fn tagged_in(&self, dir: &Path) -> impl Iterator<Item = &Tagged> + '_ {
        let mut prefix = key(dir);
        if !prefix.ends_with('\\') {
            prefix.push('\\');
        }
        let n = prefix.len();
        self.items.range(prefix.clone()..).take_while(move |(k, _)| k.starts_with(&prefix)).filter(move |(k, _)| !k[n..].contains('\\')).map(|(_, v)| v)
    }

    /// Every tagged path.
    pub fn all_paths(&self) -> Vec<PathBuf> {
        self.items.values().map(|v| v.path.clone()).collect()
    }

    pub fn paths_with(&self, id: u32) -> Vec<PathBuf> {
        self.items.values().filter(|v| v.tags.contains(&id)).map(|v| v.path.clone()).collect()
    }

    /// Whether `p` itself or anything under it carries a tag (any letter case).
    pub fn holds(&self, p: &Path) -> bool {
        let k = key(p);
        let mut under = k.clone();
        if !under.ends_with('\\') {
            under.push('\\');
        }
        self.items.contains_key(&k) || self.items.range(under.clone()..).next().is_some_and(|(key, _)| key.starts_with(&under))
    }

    /// Forgets `paths` and everything tagged under them: items that were deleted. The caller makes sure they are gone (a folder on
    /// a drive that is only unplugged keeps its tags). Issue 1722: Home counted tagged items rustyfiles itself had deleted.
    pub fn forget(&mut self, paths: &[PathBuf]) {
        for p in paths {
            let k = key(p);
            let mut under = k.clone();
            if !under.ends_with('\\') {
                under.push('\\');
            }
            self.items.remove(&k);
            let inside: Vec<String> = self.items.range(under.clone()..).take_while(|(key, _)| key.starts_with(&under)).map(|(key, _)| key.clone()).collect();
            for key in inside {
                self.items.remove(&key);
            }
        }
    }

    /// Reads the items again under today's key (issue 2187): an item saved under another spelling of
    /// its path was one no lookup reached, and one file could be in the store twice. Their tags are
    /// joined, as a tag is one per file.
    fn rekey(&mut self) {
        let old = std::mem::take(&mut self.items);
        for v in old.into_values() {
            let e = self.items.entry(key(&v.path)).or_insert_with(|| Tagged { path: v.path.clone(), tags: Vec::new() });
            for t in v.tags {
                if !e.tags.contains(&t) {
                    e.tags.push(t);
                }
            }
        }
    }

    /// The tagged paths at or under one of `roots` (what a move of `roots` would carry along).
    pub fn under(&self, roots: &[PathBuf]) -> Vec<PathBuf> {
        let roots: Vec<String> = roots.iter().map(|r| key(r)).collect();
        self.items.iter().filter(|(k, _)| roots.iter().any(|r| is_at_or_under(k, r))).map(|(_, v)| v.path.clone()).collect()
    }

    /// Keep tags when a file is renamed/moved inside the app. A folder takes what is tagged
    /// inside it along: renaming the folder alone left those items under the old path, where
    /// no lookup reached them and the gone-item prune later forgot them for good.
    pub fn moved(&mut self, from: &Path, to: &Path) {
        let from_key = key(from);
        // (the place inside the folder is read off the spelling, segment by segment, so the
        // item keeps its own letter case below the new name)
        let depth = from_key.split('\\').filter(|c| !c.is_empty()).count();
        let keys: Vec<String> = self.items.keys().filter(|k| is_at_or_under(k, &from_key)).cloned().collect();
        for k in keys {
            let Some(mut v) = self.items.remove(&k) else { continue };
            let spelled = v.path.to_string_lossy();
            // (a long path's verbatim prefix is not a segment, as `key` reads it)
            let spelled = spelled.strip_prefix(r"\\?\").filter(|r| !r.starts_with("UNC\\")).unwrap_or(&spelled).to_string();
            let inside: Vec<&str> = spelled.split(['\\', '/']).filter(|c| !c.is_empty()).skip(depth).collect();
            v.path = if inside.is_empty() {
                to.to_path_buf()
            } else {
                PathBuf::from(format!("{}\\{}", to.to_string_lossy().trim_end_matches(['\\', '/']), inside.join("\\")))
            };
            // a stale item already at the new place keeps its tags too, as in `rekey`
            let e = self.items.entry(key(&v.path)).or_insert_with(|| Tagged { path: v.path.clone(), tags: Vec::new() });
            e.path = v.path;
            for t in v.tags {
                if !e.tags.contains(&t) {
                    e.tags.push(t);
                }
            }
        }
    }

    pub fn load(path: &Path) -> Self {
        let text = match crate::read_config(path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Self::default(),
            // Not valid text (a damaged file, not a passing lock): keep it aside like a bad JSON.
            Err(e) if e.kind() == std::io::ErrorKind::InvalidData => {
                crate::backup_corrupt(path);
                return Self::default();
            }
            Err(e) => {
                log::warn!("tags load {}: {e}", path.display());
                return Self {
                    unreadable: true,
                    ..Self::default()
                };
            }
        };
        match serde_json::from_str::<TagStore>(text.trim_start_matches('\u{feff}')) {
            Ok(mut store) => {
                store.rekey();
                store
            }
            Err(_) => {
                // Unreadable: keep it aside instead of letting the next save overwrite the
                // user's tags with an empty store.
                crate::backup_corrupt(path);
                Self::default()
            }
        }
    }

    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        if self.unreadable {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "tags file could not be read; refusing to overwrite",
            ));
        }
        static LOCK: parking_lot::Mutex<u64> = parking_lot::Mutex::new(0);
        let mut n = LOCK.lock();
        *n += 1;
        if let Some(d) = path.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = path.with_extension(format!("json.{}.{}.tmp", std::process::id(), *n));
        // never replace the real file with an empty one if serialization fails
        let bytes = serde_json::to_vec_pretty(self).map_err(std::io::Error::other)?;
        std::fs::write(&tmp, bytes)?;
        std::fs::rename(tmp, path)
    }
}

/// Whether the key `k` is the key `root` or lies under it (both as [`key`] makes them).
fn is_at_or_under(k: &str, root: &str) -> bool {
    k == root || k.strip_prefix(root).is_some_and(|rest| root.ends_with('\\') || rest.starts_with('\\'))
}

/// Where tagged items went in a move: for each of `tagged`, its new path as the engine's (source, result) `pairs` tell it; an item
/// no pair speaks of is left out.
///
/// WHY: a tag followed a rename but not a move (Discord, 2026-12-17: "tags go missing when you move a file to another
/// directory"). The pairs come in three shapes, depending on the engine and on whether the move stayed on one drive: one for the
/// item itself, one for a folder above it (the folder went as a whole), or, for a tagged folder moved file by file, only ones for
/// what was inside it. The first is taken as it is, the second keeps the item's place inside the folder, the third reads the
/// folder's new place off one of its files.
pub fn moved_to(tagged: &[PathBuf], pairs: &[(PathBuf, PathBuf)]) -> Vec<(PathBuf, PathBuf)> {
    if tagged.is_empty() {
        return Vec::new();
    }
    let keyed: Vec<(String, &PathBuf, &PathBuf)> = pairs.iter().map(|(src, dst)| (key(src), src, dst)).collect();
    let depth = |p: &Path| p.components().count();
    let mut out = Vec::new();
    for item in tagged {
        let k = key(item);
        let mut above: Option<(&PathBuf, &PathBuf)> = None;
        let mut inside: Option<(&PathBuf, &PathBuf)> = None;
        let mut exact: Option<&PathBuf> = None;
        for (sk, src, dst) in keyed.iter().map(|(sk, src, dst)| (sk, *src, *dst)) {
            if *sk == k {
                exact = Some(dst);
                break;
            }
            if is_at_or_under(&k, sk) {
                // (the nearest folder above the item wins)
                if above.is_none_or(|(s, _)| depth(src) > depth(s)) {
                    above = Some((src, dst));
                }
            } else if inside.is_none() && is_at_or_under(sk, &k) {
                inside = Some((src, dst));
            }
        }
        let to = if let Some(dst) = exact {
            Some(dst.clone())
        } else if let Some((src, dst)) = above {
            Some(item.components().skip(depth(src)).fold(dst.clone(), |p, c| p.join(c)))
        } else if let Some((src, dst)) = inside {
            let down = depth(src).saturating_sub(depth(item));
            dst.ancestors().nth(down).filter(|p| depth(p) > 1).map(Path::to_path_buf)
        } else {
            None
        };
        if let Some(to) = to
            && key(&to) != k
        {
            out.push((item.clone(), to));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg_attr(not(windows), ignore = "Windows paths and APIs; a Unix test comes when the Mac port uses this")]
    fn tags_follow_a_move_in_each_shape_the_engine_reports_it() {
        let p = |s: &str| PathBuf::from(s);
        let mut t = TagStore::default();
        t.toggle(&[p(r"C:\A\one.txt"), p(r"C:\A\Folder"), p(r"C:\A\Folder\sub\deep.txt"), p(r"C:\A\Split"), p(r"C:\AB\other.txt")], 5);
        // what a move of these three would carry (not the neighbour whose name only begins the same way)
        let tagged = t.under(&[p(r"c:\a\ONE.txt"), p(r"C:\A\Folder"), p(r"C:\A\Split")]);
        assert_eq!(tagged.len(), 4);
        let pairs = [
            // the file itself, under a new name (a "keep both")
            (p(r"C:\A\one.txt"), p(r"D:\Dest\one (2).txt")),
            // a folder moved as a whole: one pair for it, none for what it holds
            (p(r"C:\A\Folder"), p(r"D:\Dest\Folder")),
            // a folder moved file by file: pairs for its files only
            (p(r"C:\A\Split\x\y.bin"), p(r"D:\Dest\Split\x\y.bin")),
        ];
        let mut went = moved_to(&tagged, &pairs);
        went.sort();
        assert_eq!(
            went,
            vec![
                (p(r"C:\A\Folder"), p(r"D:\Dest\Folder")),
                (p(r"C:\A\Folder\sub\deep.txt"), p(r"D:\Dest\Folder\sub\deep.txt")),
                (p(r"C:\A\Split"), p(r"D:\Dest\Split")),
                (p(r"C:\A\one.txt"), p(r"D:\Dest\one (2).txt")),
            ]
        );
        for (from, to) in &went {
            t.moved(from, to);
        }
        let mut now: Vec<String> = t.paths_with(5).iter().map(|p| p.to_string_lossy().into_owned()).collect();
        now.sort();
        assert_eq!(now, [r"C:\AB\other.txt", r"D:\Dest\Folder", r"D:\Dest\Folder\sub\deep.txt", r"D:\Dest\Split", r"D:\Dest\one (2).txt"]);
        // nothing tagged, or nothing moved: nothing to do
        assert!(moved_to(&[], &pairs).is_empty());
        assert!(moved_to(&[p(r"C:\Elsewhere\z.txt")], &pairs).is_empty());
    }

    #[test]
    #[cfg_attr(not(windows), ignore = "Windows paths and APIs; a Unix test comes when the Mac port uses this")]
    fn a_deleted_folder_forgets_its_own_tag_and_those_under_it_only() {
        let mut t = TagStore::default();
        let paths = [r"C:\A", r"C:\A\b.txt", r"C:\A\sub\c.txt", r"C:\AB\d.txt", r"C:\X\e.txt"].map(PathBuf::from);
        t.toggle(&paths, 5);
        assert!(t.holds(Path::new(r"c:\a\SUB")) && t.holds(Path::new(r"C:\X")) && !t.holds(Path::new(r"C:\Y")) && !t.holds(Path::new(r"C:\A\sub\c")));
        t.forget(&[PathBuf::from(r"c:\a\")]);
        let mut left: Vec<String> = t.paths_with(5).iter().map(|p| p.to_string_lossy().into_owned()).collect();
        left.sort();
        assert_eq!(left, [r"C:\AB\d.txt", r"C:\X\e.txt"]);
    }

    #[test]

    #[cfg_attr(not(windows), ignore = "Windows paths and APIs; a Unix test comes when the Mac port uses this")]
    fn the_tagged_items_of_one_folder() {
        let mut s = TagStore::default();
        let p = |x: &str| PathBuf::from(x);
        s.toggle(&[p(r"C:\Work\a.txt"), p(r"C:\Work\Sub\deep.txt"), p(r"C:\Workshop\b.txt"), p(r"C:\work\Z.txt"), p(r"D:\Work\a.txt")], 1);
        s.toggle(&[p(r"C:\Work\a.txt")], 3);
        let names = |dir: &str| -> Vec<String> { s.tagged_in(Path::new(dir)).map(|t| t.path.file_name().unwrap().to_string_lossy().into_owned()).collect() };
        assert_eq!(names(r"C:\Work"), ["a.txt", "Z.txt"], "its own items, not a subfolder's and not a folder's whose name only begins the same");
        assert_eq!(names(r"c:\WORK\"), ["a.txt", "Z.txt"], "any letter case, a trailing separator");
        assert_eq!(s.tagged_in(Path::new(r"C:\Work")).next().unwrap().tags, [1, 3]);
        assert_eq!(names(r"C:\Work\Sub"), ["deep.txt"]);
        assert!(names(r"C:\Nothing").is_empty() && names(r"E:\").is_empty());
    }

    #[test]
    fn renaming_a_folder_keeps_the_tags_of_what_is_inside_it() {
        let p = |x: &str| PathBuf::from(x);
        let mut s = TagStore::default();
        s.toggle(&[p(r"C:\Work"), p(r"C:\Work\a.txt"), p(r"C:\Work\Sub\deep.txt"), p(r"\\?\C:\Work\long.txt"), p(r"C:\Workshop\b.txt")], 5);
        s.moved(Path::new(r"c:\work"), Path::new(r"C:\Jobs"));
        let mut now: Vec<String> = s.paths_with(5).iter().map(|p| p.to_string_lossy().into_owned()).collect();
        now.sort();
        assert_eq!(now, [r"C:\Jobs", r"C:\Jobs\Sub\deep.txt", r"C:\Jobs\a.txt", r"C:\Jobs\long.txt", r"C:\Workshop\b.txt"]);
        assert!(s.has(Path::new(r"C:\Jobs\a.txt"), 5) && !s.has(Path::new(r"C:\Work\a.txt"), 5));
    }

    #[test]
    fn toggle_and_query() {
        let mut s = TagStore::default();
        let a = PathBuf::from(r"C:\A.txt");
        let b = PathBuf::from(r"C:\b.txt");
        s.toggle(&[a.clone()], 1);
        assert!(s.has(Path::new(r"c:\a.TXT"), 1));
        s.toggle(&[a.clone(), b.clone()], 1); // b lacks it → add to both
        assert!(s.has(&b, 1));
        s.toggle(&[a.clone(), b.clone()], 1); // all have → remove
        assert!(!s.has(&a, 1) && !s.has(&b, 1));
        assert!(s.items.is_empty());
        s.toggle(&[a.clone()], 2);
        s.moved(&a, Path::new(r"C:\x.txt"));
        assert_eq!(s.paths_with(2), vec![PathBuf::from(r"C:\x.txt")]);
        let json = serde_json::to_string(&s).unwrap();
        let back: TagStore = serde_json::from_str(&json).unwrap();
        assert_eq!(back.defs.len(), 7);
    }

    #[test]
    fn folder_first_color_and_trailing_slash() {
        let mut s = TagStore::default();
        let folder = PathBuf::from(r"C:\Work\Sub");
        assert_eq!(s.first_color(&folder), None);

        s.toggle(&[folder.clone()], 3);
        assert_eq!(s.first_color(&folder), Some(0xFFD60A));
        assert_eq!(s.first_color(Path::new(r"c:\work\sub\")), Some(0xFFD60A));

        s.toggle(&[folder.clone()], 5);
        assert_eq!(s.first_color(&folder), Some(0xFFD60A));

        s.toggle(&[folder.clone()], 3);
        assert_eq!(s.first_color(&folder), Some(0x0A84FF));
    }

    #[test]
    fn one_file_under_two_spellings_is_one_item_that_a_delete_forgets() {
        // The same path reaches the store spelled more than one way: a folder opened from the
        // address bar with forward slashes, a long path with its verbatim prefix, a drive root with or
        // without its separator. Each spelling was an item of its own, so Home counted the file
        // twice and permanently deleting it took only one of them off its tag, the count staying
        // up (issue 2187).
        let p = |x: &str| PathBuf::from(x);
        let mut s = TagStore::default();
        s.toggle(&[p(r"C:\A\b.txt")], 1);
        s.toggle(&[p("C:/A/b.txt")], 2);
        assert_eq!(s.items.len(), 1, "one file, one item");
        assert_eq!(s.tags_of(Path::new(r"c:\a\B.TXT")).to_vec(), [1, 2]);

        s.toggle(&[p(r"\\?\C:\A\b.txt")], 3);
        assert_eq!(s.items.len(), 1, "a long path names the same file");

        s.forget(&[p("c:/A")]);
        assert!(s.items.is_empty(), "the delete leaves nothing of it");
        assert!(s.paths_with(1).is_empty() && s.paths_with(2).is_empty() && s.paths_with(3).is_empty());

        // a drive root keeps its separator: "C:" and "C:\\" are one place
        let mut s = TagStore::default();
        s.toggle(&[p("C:")], 4);
        s.forget(&[p(r"C:\")]);
        assert!(s.items.is_empty());
    }

    #[test]
    fn a_store_written_under_another_spelling_is_read_under_todays_key() {
        // tags.json from an older version: one file kept under two spellings, a folder with its
        // trailing separator. No lookup reached those items, so Home counted them and no delete
        // took them away (issues 1722, 2187).
        let dir = std::env::temp_dir().join(format!("rf-tags-2187-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("tags.json");
        std::fs::write(
            &file,
            r#"{"defs":[],"items":{"c:/a/b.txt":{"path":"C:/A/b.txt","tags":[1]},"c:\\a\\b.txt":{"path":"C:\\A\\b.txt","tags":[2]},"c:\\a\\":{"path":"C:\\A\\","tags":[3]}},"next_id":4}"#,
        )
        .unwrap();
        let mut s = TagStore::load(&file);
        assert_eq!(s.items.len(), 2, "the file once, the folder once");
        assert_eq!(s.tags_of(Path::new(r"C:\A\b.txt")).to_vec(), [1, 2]);
        assert_eq!(s.tags_of(Path::new(r"C:\A")).to_vec(), [3]);
        s.forget(&[PathBuf::from(r"C:\A")]);
        assert!(s.items.is_empty(), "a delete takes away what it found");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[cfg(windows)]
    fn an_unreadable_store_is_not_overwritten_on_save() {
        use std::os::windows::fs::OpenOptionsExt;

        let dir = std::env::temp_dir().join(format!("rf-tags-locked-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("tags.json");

        let mut original = TagStore::default();
        let custom_id = original.add("Client", 0x123456);
        original.toggle(&[PathBuf::from(r"C:\Work\keep.txt")], custom_id);
        original.save(&file).unwrap();

        let lock = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .share_mode(0)
            .open(&file)
            .unwrap();
        let mut loaded = TagStore::load(&file);
        drop(lock);

        assert!(loaded.items.is_empty());
        loaded.toggle(&[PathBuf::from(r"C:\Work\new.txt")], 1);
        let err = loaded.save(&file).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);

        let recovered = TagStore::load(&file);
        assert!(
            recovered
                .defs
                .iter()
                .any(|d| d.id == custom_id && d.name == "Client")
        );
        assert!(recovered.has(Path::new(r"C:\Work\keep.txt"), custom_id));
        assert!(!recovered.has(Path::new(r"C:\Work\new.txt"), 1));
        recovered.save(&file).unwrap();

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Issue 4904: removing all tags clears every tag from the selected items only, without touching other items or tagged
    /// children inside a selected folder.
    #[test]
    fn clear_removes_every_tag_from_selected_paths_only() {
        let p = |x: &str| PathBuf::from(x);
        let mut s = TagStore::default();
        let a = p(r"C:\Work\a.txt");
        let b = p(r"C:\Work\b.txt");
        let folder = p(r"C:\Work\Folder");
        let inside = p(r"C:\Work\Folder\child.txt");
        let other = p(r"C:\Work\keep.txt");

        assert!(!s.any_tagged(&[]));
        assert!(!s.any_tagged(&[a.clone(), b.clone()]));

        s.toggle(&[a.clone()], 1);
        s.toggle(&[a.clone()], 2);
        s.toggle(&[folder.clone()], 3);
        s.toggle(&[inside.clone()], 4);
        s.toggle(&[other.clone()], 5);

        // mixed selection (one tagged, one untagged) and different letter case still count as tagged
        assert!(s.any_tagged(&[b.clone(), p(r"c:\work\A.TXT")]));
        assert!(!s.any_tagged(&[b.clone()]));

        s.clear(&[p(r"c:\work\A.TXT"), b.clone(), folder.clone()]);
        assert!(!s.any_tagged(&[a.clone(), b.clone(), folder.clone()]));
        assert!(s.tags_of(&a).is_empty());
        assert!(s.tags_of(&folder).is_empty());
        // a tagged child inside the cleared folder and an unselected sibling keep their tags
        assert_eq!(s.tags_of(&inside), &[4]);
        assert_eq!(s.tags_of(&other), &[5]);
    }
}
