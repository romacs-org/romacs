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
/// inbox.  Only whole names count, as `Lists/antispam` holds no spam: those
/// servers use, also after the `INBOX.` of some or the `.` of Maildir++.  What
/// is in a spam, drafts or trash folder is as it is.
#[must_use]
pub fn folder_role(folder: &str) -> FolderRole {
    let lower = folder.to_ascii_lowercase();
    let mut names = lower.rsplit('/').map(|name| name.rsplit('.').next().unwrap_or(name));
    match names.next().unwrap_or("") {
        "" | "inbox" => FolderRole::Inbox,
        "sent" | "sent mail" => FolderRole::Sent,
        own => std::iter::once(own).chain(names).find_map(holds).unwrap_or(FolderRole::Other),
    }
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
