use chrono::{DateTime, Utc};
use std::collections::BTreeMap;
use std::io::Read;
use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StoreError {
    NotFound,
    /// 412 (or 409 ConditionalRequestConflict): a conditional write lost.
    Precondition,
    /// 401/403.
    Forbidden(String),
    /// No connection, timeout or 5xx: retry later.
    Network(String),
    Other(String),
}

impl std::fmt::Display for StoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            StoreError::NotFound => write!(f, "not found"),
            StoreError::Precondition => write!(f, "precondition failed"),
            StoreError::Forbidden(m) => write!(f, "access denied: {m}"),
            StoreError::Network(m) => write!(f, "network: {m}"),
            StoreError::Other(m) => write!(f, "{m}"),
        }
    }
}

pub type SResult<T> = Result<T, StoreError>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Cond {
    None,
    /// `If-Match: <etag as returned>`
    IfMatch(String),
    /// `If-None-Match: *`
    IfNoneMatch,
}

#[derive(Debug, Clone, serde::Deserialize)]
pub struct ObjMeta {
    pub key: String,
    pub size: u64,
    pub last_modified: Option<DateTime<Utc>>,
}

/// Keys are full store keys (user prefix included).
pub trait Store: Send + Sync {
    /// Body and ETag.
    fn get(&self, key: &str) -> SResult<(Vec<u8>, String)>;
    /// Streams the object into `dest`, calling `progress(bytes so far)`.
    fn get_to_file(&self, key: &str, dest: &Path, progress: &mut dyn FnMut(u64)) -> SResult<u64>;
    /// Returns the new ETag.
    fn put(&self, key: &str, body: Vec<u8>, cond: &Cond) -> SResult<String>;
    fn delete(&self, key: &str) -> SResult<()>;
    /// All objects under `prefix` (paginated internally); with `delimiter` also the common prefixes.
    fn list(&self, prefix: &str, delimiter: Option<&str>) -> SResult<(Vec<ObjMeta>, Vec<String>)>;
    fn put_file(&self, key: &str, path: &Path, cond: &Cond, progress: &mut dyn FnMut(u64)) -> SResult<()> {
        let body = std::fs::read(path).map_err(|e| StoreError::Other(e.to_string()))?;
        let size = body.len();
        self.put(key, body, cond)?;
        progress(size as u64);
        Ok(())
    }
}

pub struct HttpStore {
    client: reqwest::blocking::Client,
    token: String,
}

impl HttpStore {
    pub fn new(dir: &Path) -> Result<Self, String> {
        let cert = std::fs::read(dir.join("cert.pem")).map_err(|e| format!("PC pairing certificate: {e}"))?;
        let cert = reqwest::Certificate::from_pem(&cert).map_err(|e| e.to_string())?;
        let token = std::fs::read_to_string(dir.join("token")).map_err(|e| e.to_string())?;
        let client = reqwest::blocking::Client::builder().add_root_certificate(cert).no_proxy()
            .redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_secs(1800))
            .build().map_err(|e| e.to_string())?;
        Ok(Self { client, token })
    }

    fn request(&self, method: reqwest::Method, key: &str) -> reqwest::blocking::RequestBuilder {
        self.client.request(method, "https://127.0.0.1:48319/objects").bearer_auth(self.token.trim()).query(&[("key", key)])
    }
}

fn send(req: reqwest::blocking::RequestBuilder) -> SResult<reqwest::blocking::Response> {
    let res = req.send().map_err(|e| StoreError::Network(e.to_string()))?;
    match res.status().as_u16() {
        200..=299 => Ok(res),
        404 => Err(StoreError::NotFound),
        412 => Err(StoreError::Precondition),
        403 => Err(StoreError::Forbidden("pairing refused".into())),
        status => Err(StoreError::Other(format!("PC returned {status}"))),
    }
}
fn condition(req: reqwest::blocking::RequestBuilder, cond: &Cond) -> reqwest::blocking::RequestBuilder {
    match cond {
        Cond::None => req,
        Cond::IfNoneMatch => req.header("If-None-Match", "*"),
        Cond::IfMatch(tag) => req.header("If-Match", tag),
    }
}
fn etag(r: &reqwest::blocking::Response) -> String {
    r.headers().get("etag").and_then(|v| v.to_str().ok()).unwrap_or("").to_string()
}

impl Store for HttpStore {
    fn get(&self, key: &str) -> SResult<(Vec<u8>, String)> {
        let r = send(self.request(reqwest::Method::GET, key))?;
        let e = etag(&r);
        Ok((r.bytes().map_err(|e| StoreError::Network(e.to_string()))?.to_vec(), e))
    }

    fn get_to_file(&self, key: &str, dest: &Path, progress: &mut dyn FnMut(u64)) -> SResult<u64> {
        let mut r = send(self.request(reqwest::Method::GET, key))?;
        let mut f = std::fs::File::create(dest).map_err(|e| StoreError::Other(e.to_string()))?;
        let (mut buf, mut n) = (vec![0u8; 1 << 20], 0u64);
        loop {
            let k = r.read(&mut buf).map_err(|e| StoreError::Network(e.to_string()))?;
            if k == 0 {
                return Ok(n);
            }
            std::io::Write::write_all(&mut f, &buf[..k]).map_err(|e| StoreError::Other(e.to_string()))?;
            n += k as u64;
            progress(n);
        }
    }

    fn put(&self, key: &str, body: Vec<u8>, cond: &Cond) -> SResult<String> {
        Ok(etag(&send(condition(self.request(reqwest::Method::PUT, key), cond).body(body))?))
    }
    fn put_file(&self, key: &str, path: &Path, cond: &Cond, progress: &mut dyn FnMut(u64)) -> SResult<()> {
        let file = std::fs::File::open(path).map_err(|e| StoreError::Other(e.to_string()))?;
        let size = file.metadata().map_err(|e| StoreError::Other(e.to_string()))?.len();
        send(condition(self.request(reqwest::Method::PUT, key), cond).body(file))?;
        progress(size);
        Ok(())
    }
    fn delete(&self, key: &str) -> SResult<()> {
        send(self.request(reqwest::Method::DELETE, key)).map(|_| ())
    }
    fn list(&self, prefix: &str, delimiter: Option<&str>) -> SResult<(Vec<ObjMeta>, Vec<String>)> {
        let req = self.request(reqwest::Method::GET, "").query(&[("prefix", prefix), ("delimiter", delimiter.unwrap_or(""))]);
        serde_json::from_reader(send(req)?).map_err(|e| StoreError::Other(e.to_string()))
    }
}

struct FakeObj {
    body: Vec<u8>,
    etag: String,
    modified: DateTime<Utc>,
}

#[derive(Default)]
struct FakeInner {
    objs: BTreeMap<String, FakeObj>,
    counter: u64,
    offline: bool,
    supports_conditions: bool,
    now: Option<DateTime<Utc>>,
    /// Called before each conditional PUT of the given key, once (to simulate a racing device).
    race: Option<(String, Vec<u8>)>,
}

/// In-memory store for tests. Simulates conditional writes.
pub struct FakeStore(Mutex<FakeInner>);

impl Default for FakeStore {
    fn default() -> Self {
        FakeStore(Mutex::new(FakeInner { supports_conditions: true, ..Default::default() }))
    }
}

impl FakeStore {
    pub fn set_offline(&self, v: bool) {
        self.0.lock().unwrap().offline = v;
    }
    /// Make conditional headers be ignored (like a store without support).
    pub fn set_ignore_conditions(&self) {
        self.0.lock().unwrap().supports_conditions = false;
    }
    pub fn set_now(&self, t: DateTime<Utc>) {
        self.0.lock().unwrap().now = Some(t);
    }
    /// Before the next conditional write to `key`, overwrite it with `body` (another device wins).
    pub fn race_once(&self, key: &str, body: Vec<u8>) {
        self.0.lock().unwrap().race = Some((key.to_string(), body));
    }
    pub fn keys(&self) -> Vec<String> {
        self.0.lock().unwrap().objs.keys().cloned().collect()
    }
    pub fn raw(&self, key: &str) -> Option<Vec<u8>> {
        self.0.lock().unwrap().objs.get(key).map(|o| o.body.clone())
    }
    pub fn put_raw(&self, key: &str, body: Vec<u8>) {
        let mut g = self.0.lock().unwrap();
        Self::store(&mut g, key, body);
    }
    /// Pretend the object was written at `t` (GC age tests).
    pub fn set_modified(&self, key: &str, t: DateTime<Utc>) {
        if let Some(o) = self.0.lock().unwrap().objs.get_mut(key) {
            o.modified = t;
        }
    }

    fn store(g: &mut FakeInner, key: &str, body: Vec<u8>) -> String {
        g.counter += 1;
        let etag = format!("\"{:x}-{}\"", g.counter, body.len());
        let modified = g.now.unwrap_or_else(Utc::now);
        g.objs.insert(key.to_string(), FakeObj { body, etag: etag.clone(), modified });
        etag
    }

    fn check(g: &mut FakeInner, key: &str, cond: &Cond) -> SResult<()> {
        if g.offline {
            return Err(StoreError::Network("offline".into()));
        }
        if let Some((k, b)) = g.race.take() {
            if k == key {
                Self::store(g, &k, b);
            } else {
                g.race = Some((k, b));
            }
        }
        if !g.supports_conditions {
            return Ok(());
        }
        let cur = g.objs.get(key).map(|o| o.etag.clone());
        match (cond, cur) {
            (Cond::IfNoneMatch, Some(_)) => Err(StoreError::Precondition),
            (Cond::IfMatch(_), None) => Err(StoreError::Precondition),
            (Cond::IfMatch(e), Some(c)) if *e != c => Err(StoreError::Precondition),
            _ => Ok(()),
        }
    }

    fn online(g: &FakeInner) -> SResult<()> {
        if g.offline {
            Err(StoreError::Network("offline".into()))
        } else {
            Ok(())
        }
    }
}

impl Store for FakeStore {
    fn get(&self, key: &str) -> SResult<(Vec<u8>, String)> {
        let g = self.0.lock().unwrap();
        Self::online(&g)?;
        g.objs.get(key).map(|o| (o.body.clone(), o.etag.clone())).ok_or(StoreError::NotFound)
    }
    fn get_to_file(&self, key: &str, dest: &Path, progress: &mut dyn FnMut(u64)) -> SResult<u64> {
        let (b, _) = self.get(key)?;
        std::fs::write(dest, &b).map_err(|e| StoreError::Other(e.to_string()))?;
        progress(b.len() as u64);
        Ok(b.len() as u64)
    }
    fn put(&self, key: &str, body: Vec<u8>, cond: &Cond) -> SResult<String> {
        let mut g = self.0.lock().unwrap();
        Self::check(&mut g, key, cond)?;
        Ok(Self::store(&mut g, key, body))
    }
    fn delete(&self, key: &str) -> SResult<()> {
        let mut g = self.0.lock().unwrap();
        Self::online(&g)?;
        g.objs.remove(key);
        Ok(())
    }
    fn list(&self, prefix: &str, delimiter: Option<&str>) -> SResult<(Vec<ObjMeta>, Vec<String>)> {
        let g = self.0.lock().unwrap();
        Self::online(&g)?;
        let (mut objs, mut prefixes) = (Vec::new(), Vec::new());
        for (k, o) in g.objs.range(prefix.to_string()..).take_while(|(k, _)| k.starts_with(prefix)) {
            let rest = &k[prefix.len()..];
            match delimiter.and_then(|d| rest.find(d).map(|i| (i, d))) {
                Some((i, d)) => {
                    let p = format!("{prefix}{}{d}", &rest[..i]);
                    if prefixes.last() != Some(&p) {
                        prefixes.push(p);
                    }
                }
                None => objs.push(ObjMeta { key: k.clone(), size: o.body.len() as u64, last_modified: Some(o.modified) }),
            }
        }
        Ok((objs, prefixes))
    }
}
