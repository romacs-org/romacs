//! When the ad blocker goes to the network, counted by a server of the
//! test's own; curl does the fetching.

use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, mpsc};
use std::time::Duration;

use romacs_browser::adblock::BlockerConfig;
use romacs_browser::adblock::fetch::Blocker;

const RULE: &str = "||ad.example^$script\n";

/// A filter list served over HTTP, and a cache directory for it.
struct Served {
    url: String,
    fetches: Arc<AtomicUsize>,
    dir: PathBuf,
}

impl Served {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("romacs-adblock-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let listener = TcpListener::bind("127.0.0.1:0").expect("a port");
        let url = format!("http://{}/list.txt", listener.local_addr().expect("its address"));
        let fetches = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&fetches);
        std::thread::spawn(move || {
            for mut stream in listener.incoming().flatten() {
                let request = BufReader::new(stream.try_clone().expect("a reader"));
                request.lines().map_while(Result::ok).take_while(|line| !line.is_empty()).for_each(drop);
                count.fetch_add(1, Ordering::SeqCst);
                let _ = write!(stream, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{RULE}", RULE.len());
            }
        });
        Self { url, fetches, dir }
    }

    /// The configuration of this list alone, MORE changed in it.
    fn config(&self, more: &serde_json::Value) -> BlockerConfig {
        let mut config = serde_json::json!({ "lists": [self.url], "cacheDir": self.dir });
        config.as_object_mut().expect("an object").extend(more.as_object().expect("an object").clone());
        serde_json::from_value(config).expect("a configuration")
    }

    /// The fetches a new helper given CONFIG makes by itself: none come
    /// later than a worker that takes the cache for none would make them.
    fn fetches_of_a_start(&self, config: &BlockerConfig) -> usize {
        let before = self.fetches.load(Ordering::SeqCst);
        let blocker = Blocker::new(Arc::new(|| {}));
        blocker.configure(config);
        std::thread::sleep(Duration::from_millis(1500));
        while blocker.is_updating() { std::thread::sleep(Duration::from_millis(20)); }
        self.fetches.load(Ordering::SeqCst) - before
    }
}

impl Drop for Served {
    fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.dir); }
}

fn refreshed(blocker: &Blocker) -> Result<(), String> {
    let (done, wait) = mpsc::channel();
    blocker.trigger_refresh(Some(Box::new(move |result| { let _ = done.send(result); })));
    wait.recv_timeout(Duration::from_secs(30)).expect("an answer")
}

/// A helper starts with every session that opens a page.
#[test]
fn a_start_fetches_lists_only_when_enabled_and_not_cached() {
    let served = Served::new("starts");
    let json = |more| served.config(&more);
    let off = json(serde_json::json!({ "enabled": false }));
    let (on, never) = (json(serde_json::json!({})), json(serde_json::json!({ "refreshSeconds": 0 })));
    assert_eq!(served.fetches_of_a_start(&off), 0, "disabled, with nothing cached");
    assert_eq!(served.fetches_of_a_start(&on), 1, "nothing cached");
    assert_eq!(served.fetches_of_a_start(&on), 0, "a fresh cache");
    assert_eq!(served.fetches_of_a_start(&never), 0, "cached, refreshes off");
    let trusted = json(serde_json::json!({ "lists": [{ "url": served.url, "trusted": true }] }));
    assert_eq!(served.fetches_of_a_start(&trusted), 1, "the list is trusted now");
}

/// An upgrade brings a new scriptlet catalogue, the cache fresh.
#[test]
fn a_catalogue_named_at_the_start_is_used_without_a_fetch() {
    let served = Served::new("catalogue");
    let catalogue = |count: usize| {
        let path = served.dir.join("bundled.json");
        let entries: Vec<_> = (0..count).map(|n| serde_json::json!({ "name": format!("a{n}.js"), "aliases": [],
            "kind": { "mime": "application/javascript" }, "content": "", "dependencies": [], "permission": 0 })).collect();
        std::fs::create_dir_all(&served.dir).expect("dir");
        std::fs::write(&path, serde_json::to_vec(&entries).expect("json")).expect("write");
        path
    };
    let config = served.config(&serde_json::json!({ "resourcesPath": catalogue(1) }));
    let blocker = Blocker::new(Arc::new(|| {}));
    blocker.configure(&BlockerConfig { resources_path: None, ..config.clone() });
    refreshed(&blocker).expect("the list");
    let fetched = served.fetches.load(Ordering::SeqCst);
    catalogue(2);
    blocker.configure(&config);
    assert_eq!(blocker.state().load().meta.resources, 2);
    assert_eq!(served.fetches.load(Ordering::SeqCst), fetched);
}
