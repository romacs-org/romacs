//! What a mail folder is for, by its name alone.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FolderRole {
    Inbox,
    Sent,
    Spam,
    Drafts,
    Trash,
    Other,
}

/// The role of `folder`, a path relative to the mail root, which itself is an
/// inbox.  Only whole names count, those servers use, as `Lists/antispam`
/// holds no spam.  What is in a spam, drafts or trash folder is as it is.
#[must_use]
pub fn folder_role(folder: &str) -> FolderRole {
    let lower = folder.to_ascii_lowercase();
    let mut names = lower.rsplit('/').flat_map(|part| names_in(part).rev());
    match names.next() {
        None | Some("inbox") => FolderRole::Inbox,
        Some("sent" | "sent mail") => FolderRole::Sent,
        Some(own) => std::iter::once(own).chain(names).find_map(holds).unwrap_or(FolderRole::Other),
    }
}

/// The folders `part` of a path names, each in the one before.  Maildir++ and
/// some servers nest by dots, as `.Spam.2024` or `INBOX.Spam`; elsewhere a dot
/// is of the name, as in `alice.junk`.
fn names_in(part: &str) -> impl DoubleEndedIterator<Item = &str> {
    let nested = part.starts_with('.') || part.starts_with("inbox.");
    part.split(move |c| nested && c == '.').filter(|name| !name.is_empty())
}

/// The role a folder of this name has with all that is in it.
fn holds(name: &str) -> Option<FolderRole> {
    match name {
        "spam" | "junk" | "junk e-mail" | "junk email" | "junk mail" => Some(FolderRole::Spam),
        "draft" | "drafts" => Some(FolderRole::Drafts),
        "trash" => Some(FolderRole::Trash),
        _ => None,
    }
}
