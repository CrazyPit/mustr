//! The user's own order of projects, workspaces and agents. Each keeps its place
//! in its manifest; one without a place comes after those that have one.

use crate::error::{Error, Result};

/// Something the user can arrange.
pub(crate) trait Arranged {
    const KIND: &'static str;
    fn slug(&self) -> &str;
    fn place(&mut self) -> &mut Option<u32>;
}

/// Puts `slugs` first, in this order, and whatever they leave out behind them, as
/// it was. Returns the items whose place changed, to be saved.
pub(crate) fn arrange<T: Arranged>(mut items: Vec<T>, slugs: &[String]) -> Result<Vec<T>> {
    for slug in slugs {
        if !items.iter().any(|item| item.slug() == slug) {
            return Err(Error::NotFound {
                kind: T::KIND,
                slug: slug.clone(),
            });
        }
    }
    let wanted = |item: &T| slugs.iter().position(|s| s == item.slug());
    items.sort_by_key(|item| wanted(item).unwrap_or(usize::MAX)); // stable
    let mut changed = Vec::new();
    for (i, mut item) in (0u32..).zip(items) {
        if item.place().replace(i) != Some(i) {
            changed.push(item);
        }
    }
    Ok(changed)
}
