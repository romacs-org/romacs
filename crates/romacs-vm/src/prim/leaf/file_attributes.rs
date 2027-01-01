use super::{Fault, Leaf, Out, Value, Vm, data, hash};

impl Leaf<'_> {
    pub(crate) fn file_system_bytes(path: &str) -> std::io::Result<[i128; 3]> {
        let path = std::ffi::CString::new(path).map_err(|_| std::io::Error::from_raw_os_error(libc::EINVAL))?;
        let usage = crate::host::statvfs(&path)?;
        let block = i128::from(usage.fragment);
        Ok([i128::from(usage.blocks) * block, i128::from(usage.free) * block, i128::from(usage.available.cast_signed()) * block])
    }

    /// Dired binds (FILE USERS . GROUPS) only around the named call for FILE.
    /// Other calls, including ones from advice, must not inherit its tables.
    pub(crate) fn file_attribute_name_tables(&mut self, filename: Value) -> Option<(Value, Value)> {
        let slot = *self.vm.names.get("romacs--file-attribute-names")?;
        let binding = self.vm.variable_value(slot).ok()?;
        let (file, names) = self.pair(binding)?;
        if file != filename { return None; }
        let (users, groups) = self.pair(names)?;
        let valid = |v| !Vm::image_value(v) && matches!(self.vm.object_if(v),
            Some(data::Object::HashTable(t)) if t.tests_by(hash::Test::Eq) && t.weakness == hash::Weakness::None);
        (users != groups && valid(users) && valid(groups)).then_some((users, groups))
    }

    /// Copy the listing's name. A peer can run while the other ID is resolved.
    pub(crate) fn cached_identity(&self, id: u32, table: Value) -> Option<Vec<u8>> {
        let value = self.vm.eq_hash_get(table, Value::expect_fixnum(id))?;
        let name = self.string_ref(value)?.as_str()?;
        (!name.as_bytes().contains(&0)).then(|| name.as_bytes().to_vec())
    }

    /// Only a new host name goes into TABLE. Return a fresh string for
    /// either source, or the numeric ID when the host supplied no name.
    pub(crate) fn file_attribute_identity(&mut self, id: u32, row: Option<Vec<u8>>, table: Value) -> Out {
        let key = Value::expect_fixnum(id);
        let Some(bytes) = row else { return Ok(key) };
        let multibyte = !bytes.is_ascii();
        if table != Value::NIL {
            let saved = self.make_string(bytes.clone(), multibyte);
            self.vm.declaration_hash_put(table, key, saved).map_err(Fault::Error)?;
        }
        Ok(self.make_string(bytes, multibyte))
    }

    /// One listing remembers names and genuine absences. A failed NSS
    /// request leaves the ID numeric and the next row free to retry.
    pub(crate) fn identity_name<E>(
        id: u32, group: bool, cache: Option<&mut rustc_hash::FxHashMap<u32, Option<String>>>,
        poll: impl FnMut() -> Result<(), E>,
    ) -> Result<Option<Vec<u8>>, E> {
        resolve_name(id, cache, poll, |buffer| {
            if group { crate::host::group_by_gid(id, buffer) }
            else { crate::host::user_by_uid(id, buffer).and_then(|entry| entry.name.ok_or(0)) }
        })
    }
}

fn resolve_name<E>(
    id: u32, cache: Option<&mut rustc_hash::FxHashMap<u32, Option<String>>>,
    mut poll: impl FnMut() -> Result<(), E>, mut lookup: impl FnMut(usize) -> Result<Vec<u8>, i32>,
) -> Result<Option<Vec<u8>>, E> {
    use std::collections::hash_map::Entry;
    let slot = match cache.map(|names| names.entry(id)) {
        Some(Entry::Occupied(hit)) => return Ok(hit.get().as_ref().map(|name| name.as_bytes().to_vec())),
        Some(Entry::Vacant(slot)) => Some(slot),
        None => None,
    };
    let mut buffer = 1024;
    let name = loop {
        poll()?;
        let result = lookup(buffer);
        poll()?;
        match result {
            Err(libc::ERANGE) if buffer < 1_048_576 => buffer *= 2,
            Err(0) => break None,
            Ok(bytes) => break String::from_utf8(bytes).ok(),
            Err(_) => return Ok(None),
        }
    };
    if let Some(slot) = slot { slot.insert(name.clone()); }
    Ok(name.map(String::into_bytes))
}

#[test]
fn file_system_bytes_rejects_embedded_nuls_before_stat() {
    let result = Leaf::file_system_bytes("/\0missing");
    assert!(result.is_err_and(|e| e.raw_os_error() == Some(libc::EINVAL)));
}

#[test]
fn file_attributes_cache_absence_but_retry_after_quit_or_host_error() {
    let mut users = rustc_hash::FxHashMap::default();
    let mut groups = rustc_hash::FxHashMap::default();
    let ready = || Ok::<_, ()>(());
    let mut polls = 0;
    let quit = || {
        polls += 1;
        if polls == 2 { Err(()) } else { Ok(()) }
    };
    assert_eq!(resolve_name(7, Some(&mut users), quit, |_| Ok(b"cut short".to_vec())), Err(()));
    assert!(users.is_empty());
    assert_eq!(resolve_name(7, Some(&mut users), ready, |_| Err(libc::EIO)), Ok(None));
    let mut calls = 0;
    for _ in 0..2 {
        for (cache, expected) in [(&mut users, "user"), (&mut groups, "group")] {
            let name = resolve_name(7, Some(cache), ready, |size| {
                calls += 1;
                if size < 2048 { return Err(libc::ERANGE); }
                Ok(expected.as_bytes().to_vec())
            });
            assert_eq!(name, Ok(Some(expected.as_bytes().to_vec())));
        }
        let missing = resolve_name(9, Some(&mut users), ready, |_| { calls += 1; Err(0) });
        assert_eq!(missing, Ok(None));
    }
    assert_eq!(calls, 5);
}
