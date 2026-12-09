//! Linux provider credential files.
//!
//! Windows and macOS keep AI tokens, translation secrets and speech keys in the shared preferences document, because the shell itself sends those requests. On Linux the network requests belong to the user's provider services: `msime-linux-online-provider` reads `ai-provider.json` and `tencent-provider.json`, and `msime-linux-voice-provider` reads `voice-provider.json`, all from `$XDG_CONFIG_HOME/msime-client` and on every request. This module lets the settings page write those files instead of asking the user to hand-edit JSON: the provider picks the change up on the next request, without a restart. The voice service starts without the file, because on-device recognition (`local`) reads no credential and polishing credentials alone are a file it accepts; saving a voice credential still enables its socket unit, so a socket left disabled by an earlier setup or version comes back once the user configures voice input.
//!
//! The files follow the provider's own reader (`load_private_config`, `load_ai_config`, `load_tencent_config`): a regular file owned by this user with no group or other bits, at most 16 KiB, published by rename so the provider never reads a half-written document. Validation mirrors the provider's, so a document this module writes is one the provider accepts - the AI file is validated as a whole, and a single bad profile would disable every provider in it.
//!
//! The React surface only learns which providers have a credential and the endpoint and model each one is bound to. Secrets travel from the webview into this process and never back.

use super::config_home;
use msime_client_core::preferences::volcengine_successor_model;
use msime_client_core::{has_disallowed_control_with_options, is_ascii_graphic, is_bounded_chars};
use msime_client_providers::voice::tencent_asr::{valid_model, valid_secret_key, DEFAULT_ENDPOINT};
use reqwest::Url;
use serde::Serialize;
use serde_json::{Map, Value};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// The provider's `load_private_config` reads at most this many bytes.
const MAX_PROVIDER_CONFIG_BYTES: usize = 16 * 1024;
/// The provider's `load_ai_config` rejects more profiles than this.
const MAX_AI_PROFILES: usize = 16;
const AI_FILE: &str = "ai-provider.json";
const TENCENT_FILE: &str = "tencent-provider.json";
const VOICE_FILE: &str = "voice-provider.json";
/// The voice provider's `LOCAL_PROVIDER`: on-device recognition, whose file entry, when a user writes one, carries only the provider name.
const LOCAL_ASR_PROVIDER: &str = "local";
/// 语音服务的 `ASR_PROVIDERS` 与 `POLISH_PROVIDERS`。腾讯云和别的识别服务一样由设置页写入；
/// 润色仍没有腾讯服务。
const ASR_PROVIDERS: [&str; 8] = [
    "openai",
    "groq",
    "siliconflow",
    "everyapi",
    "mistral",
    "bailian",
    "doubao",
    "tencent",
];
const POLISH_PROVIDERS: [&str; 4] = ["openai", "groq", "siliconflow", "deepseek"];
/// The voice provider's default Doubao resource when an entry names none.
const DOUBAO_DEFAULT_RESOURCE: &str = "volc.seedasr.sauc.duration";
/// The voice provider's bound on each Doubao field.
const MAX_DOUBAO_FIELD: usize = 512;

/// Serialises read-modify-write of the two files within this process.
static WRITE_LOCK: Mutex<()> = Mutex::new(());

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum CredentialError {
    /// No usable `$XDG_CONFIG_HOME` or `$HOME`.
    Location,
    /// The existing file is not one this host or the provider would accept: wrong owner or mode, a symlink, too large, or not the expected JSON.
    Existing,
    Storage,
    InvalidProvider,
    InvalidEndpoint,
    InvalidModel,
    InvalidToken,
    TokenRequired,
    TooManyProfiles,
    InvalidSecret,
    InvalidRegion,
}

impl CredentialError {
    fn code(&self) -> &'static str {
        match self {
            Self::Location => "provider_credentials_location",
            Self::Existing => "provider_credentials_existing_invalid",
            Self::Storage => "provider_credentials_storage",
            Self::InvalidProvider => "provider_credentials_invalid_provider",
            Self::InvalidEndpoint => "provider_credentials_invalid_endpoint",
            Self::InvalidModel => "provider_credentials_invalid_model",
            Self::InvalidToken => "provider_credentials_invalid_token",
            Self::TokenRequired => "provider_credentials_token_required",
            Self::TooManyProfiles => "provider_credentials_too_many_profiles",
            Self::InvalidSecret => "provider_credentials_invalid_secret",
            Self::InvalidRegion => "provider_credentials_invalid_region",
        }
    }
}

#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AiCredentialStatus {
    provider: String,
    endpoint: String,
    model: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TencentCredentialStatus {
    region: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProviderCredentialStatus {
    ai: Vec<AiCredentialStatus>,
    /// The AI file exists but the provider would refuse it, so no AI provider works until it is saved again or removed.
    ai_invalid: bool,
    tencent: Option<TencentCredentialStatus>,
    tencent_invalid: bool,
    voice_asr: Vec<VoiceCredentialStatus>,
    voice_polish: Vec<VoiceCredentialStatus>,
    /// The voice file exists but the provider would refuse it, so voice input does not start until it is saved again or removed.
    voice_invalid: bool,
}

/// A stored voice entry as the settings page may see it. `model` and `endpoint` are what the file holds, empty when the entry leaves them to the provider's defaults.
#[derive(Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceCredentialStatus {
    provider: String,
    model: String,
    endpoint: String,
    /// Doubao recognition only.
    resource_id: Option<String>,
    auth_mode: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceSaveResponse {
    status: ProviderCredentialStatus,
    /// Whether `systemctl --user` accepted enabling the voice socket unit after a save; always true after a removal, which leaves the unit alone because on-device recognition needs the service without any file. False on a system without the user manager or without the unit installed; the file is saved either way.
    service_updated: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum VoiceKind {
    Asr,
    Polish,
}

impl VoiceKind {
    fn parse(value: &str) -> Result<Self, CredentialError> {
        match value {
            "asr" => Ok(Self::Asr),
            "polish" => Ok(Self::Polish),
            _ => Err(CredentialError::InvalidProvider),
        }
    }

    fn key(self) -> &'static str {
        match self {
            Self::Asr => "asr",
            Self::Polish => "polish",
        }
    }

    fn providers(self) -> &'static [&'static str] {
        match self {
            Self::Asr => &ASR_PROVIDERS,
            Self::Polish => &POLISH_PROVIDERS,
        }
    }

    /// The most entries of this kind the provider accepts: one per credential provider, plus the `local` recognition entry a user may have written by hand.
    fn max_entries(self) -> usize {
        self.providers().len() + usize::from(self == Self::Asr)
    }
}

/// One voice credential as the settings page submits it. `None` secrets keep the stored value.
pub(crate) struct VoiceCredential<'a> {
    pub kind: VoiceKind,
    pub provider: &'a str,
    pub endpoint: &'a str,
    pub model: &'a str,
    pub token: Option<&'a str>,
    /// Doubao legacy console authentication only.
    pub app_key: Option<&'a str>,
    /// 腾讯云 AppID。`None` 或空白表示保留已保存的值。
    pub app_id: Option<&'a str>,
    /// 腾讯云 SecretID。`None` 或空白表示保留已保存的值。
    pub secret_id: Option<&'a str>,
    pub resource_id: &'a str,
    pub auth_mode: &'a str,
}

/// `$XDG_CONFIG_HOME/msime-client`, resolved the way `msime-linux-provider-session` resolves it: a relative `XDG_CONFIG_HOME` is an error, not a fallback.
fn config_directory() -> Result<PathBuf, CredentialError> {
    let xdg = std::env::var_os("XDG_CONFIG_HOME").filter(|value| !value.is_empty());
    if xdg
        .as_deref()
        .is_some_and(|value| !Path::new(value).is_absolute())
    {
        return Err(CredentialError::Location);
    }
    config_home(xdg.as_deref(), std::env::var_os("HOME").as_deref())
        .map(|base| {
            base.join(
                &msime_client_core::edition::Edition::linux_package_identity_or_full()
                    .client_directory,
            )
        })
        .ok_or(CredentialError::Location)
}

/// The document at `path`, `None` when there is none. A file the provider's reader would refuse is an error rather than something to overwrite: the user may have put it there by hand.
fn read_private(path: &Path) -> Result<Option<Map<String, Value>>, CredentialError> {
    let parent = path.parent().ok_or(CredentialError::Storage)?;
    super::reject_symlink_ancestors(parent).map_err(|_| CredentialError::Storage)?;
    let file_name = path.file_name().ok_or(CredentialError::Storage)?;
    let file = match super::open_private_at(parent, file_name) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) if error.kind() == std::io::ErrorKind::InvalidInput => {
            return Err(CredentialError::Existing)
        }
        Err(_) => return Err(CredentialError::Storage),
    };
    let metadata = file.metadata().map_err(|_| CredentialError::Storage)?;
    if !metadata.is_file()
        || metadata.uid() != rustix::process::geteuid().as_raw()
        || metadata.mode() & 0o077 != 0
        || metadata.len() > MAX_PROVIDER_CONFIG_BYTES as u64
    {
        return Err(CredentialError::Existing);
    }
    // The file can grow after symlink_metadata returns. Read through a bounded handle so a
    // concurrent replacement cannot turn the size check into an unbounded allocation.
    let mut bytes = Vec::with_capacity(
        usize::try_from(metadata.len().min(MAX_PROVIDER_CONFIG_BYTES as u64 + 1)).unwrap_or(0),
    );
    file.take(MAX_PROVIDER_CONFIG_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| CredentialError::Storage)?;
    if bytes.len() > MAX_PROVIDER_CONFIG_BYTES {
        return Err(CredentialError::Existing);
    }
    let text = std::str::from_utf8(&bytes).map_err(|_| CredentialError::Storage)?;
    match serde_json::from_str::<Value>(text) {
        Ok(Value::Object(map)) => Ok(Some(map)),
        _ => Err(CredentialError::Existing),
    }
}

/// Publish serialized `document` at `path` owner-only, or remove the file when there is nothing left to store.
fn write_private_at(
    directory: &std::os::fd::OwnedFd,
    file_name: &OsStr,
    value: &[u8],
) -> Result<(), CredentialError> {
    if value.len() > MAX_PROVIDER_CONFIG_BYTES {
        return Err(CredentialError::TooManyProfiles);
    }

    // Keep the temporary name in the opened directory too. O_EXCL prevents a
    // concurrent symlink from redirecting the create after stale cleanup.
    let mut temporary_name = file_name.to_os_string();
    temporary_name.push(".new");
    let _ = rustix::fs::unlinkat(directory, &temporary_name, rustix::fs::AtFlags::empty());
    let descriptor = rustix::fs::openat(
        directory,
        &temporary_name,
        rustix::fs::OFlags::WRONLY
            | rustix::fs::OFlags::CREATE
            | rustix::fs::OFlags::EXCL
            | rustix::fs::OFlags::CLOEXEC,
        rustix::fs::Mode::from_raw_mode(0o600),
    )
    .map_err(|_| CredentialError::Storage)?;
    let mut file: std::fs::File = descriptor.into();
    let written = file
        .write_all(value)
        .and_then(|()| file.sync_all())
        .map_err(|_| CredentialError::Storage);
    drop(file);
    if let Err(error) = written {
        let _ = rustix::fs::unlinkat(directory, &temporary_name, rustix::fs::AtFlags::empty());
        return Err(error);
    }
    if rustix::fs::renameat(directory, &temporary_name, directory, file_name).is_err() {
        let _ = rustix::fs::unlinkat(directory, &temporary_name, rustix::fs::AtFlags::empty());
        return Err(CredentialError::Storage);
    }
    Ok(())
}

fn write_private(path: &Path, document: Option<&Value>) -> Result<(), CredentialError> {
    let parent = path.parent().ok_or(CredentialError::Storage)?;
    super::reject_symlink_ancestors(parent).map_err(|_| CredentialError::Storage)?;
    let Some(document) = document else {
        return match crate::shared::atomic_file::remove_private(path) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(_) => Err(CredentialError::Storage),
        };
    };
    let mut value = serde_json::to_vec_pretty(document).map_err(|_| CredentialError::Storage)?;
    value.push(b'\n');
    if value.len() > MAX_PROVIDER_CONFIG_BYTES {
        return Err(CredentialError::TooManyProfiles);
    }
    if !super::create_directory_and_check(parent).map_err(|_| CredentialError::Storage)? {
        return Err(CredentialError::Storage);
    }
    let directory = super::open_private_directory(parent).map_err(|_| CredentialError::Storage)?;
    rustix::fs::fchmod(&directory, rustix::fs::Mode::from_raw_mode(0o700))
        .map_err(|_| CredentialError::Storage)?;
    let file_name = path.file_name().ok_or(CredentialError::Storage)?;
    write_private_at(&directory, file_name, &value)
}

/// Surrounding whitespace the provider strips before it validates.
fn trim_pasted(value: &str) -> &str {
    value.trim_matches([' ', '\t', '\r', '\n'])
}

/// 腾讯条目的裁剪与共享 Rust、Python 运行期一致：Unicode White_Space，而不是只有 ASCII 空白。
fn trim_tencent(value: &str) -> &str {
    value.trim()
}

/// 腾讯云的一项凭据：这次提交了非空值就用它，否则保留文件里已有的值。
fn tencent_kept_field(incoming: Option<&str>, entry: &Map<String, Value>, key: &str) -> String {
    match incoming.map(trim_tencent) {
        Some(value) if !value.is_empty() => value.to_owned(),
        _ => trim_tencent(entry_text(entry, key)).to_owned(),
    }
}

/// A secret as the provider accepts it: printable ASCII, and not an obvious placeholder.
fn valid_secret(value: &str) -> bool {
    !value.is_empty()
        && is_ascii_graphic(value)
        && !value.starts_with('<')
        && !value.starts_with("FAKESECRET_")
}

/// 规则在 client-providers 的 `ai::endpoint`：https 不限主机，http 只能指向本机或局域网。provider 脚本读这份文件时按同一规则再查一次。
fn valid_endpoint(value: &str) -> bool {
    msime_client_providers::ai::endpoint::is_allowed(value)
}

type AiEntries = BTreeMap<String, Map<String, Value>>;

/// Every AI entry in the document keyed by provider, whether it sits at the top level or under `profiles`. Extra keys in an entry are kept so a hand-written field survives a save.
fn ai_entries(document: &Map<String, Value>) -> Result<AiEntries, CredentialError> {
    let mut entries = AiEntries::new();
    if document.contains_key("provider") {
        let provider = document
            .get("provider")
            .and_then(Value::as_str)
            .ok_or(CredentialError::Existing)?;
        let mut entry = document.clone();
        entry.remove("profiles");
        entries.insert(provider.to_owned(), entry);
    }
    match document.get("profiles") {
        None => {}
        Some(Value::Object(profiles)) => {
            for (provider, entry) in profiles {
                let Value::Object(entry) = entry else {
                    return Err(CredentialError::Existing);
                };
                if entries.contains_key(provider) {
                    return Err(CredentialError::Existing);
                }
                let mut entry = entry.clone();
                entry.insert("provider".into(), Value::String(provider.clone()));
                entries.insert(provider.clone(), entry);
            }
        }
        Some(_) => return Err(CredentialError::Existing),
    }
    Ok(entries)
}

fn entry_text<'a>(entry: &'a Map<String, Value>, key: &str) -> &'a str {
    entry.get(key).and_then(Value::as_str).unwrap_or_default()
}

/// The checks `load_ai_config` applies to each entry.
fn validate_ai_entry(entry: &Map<String, Value>) -> Result<(), CredentialError> {
    let provider = trim_pasted(entry_text(entry, "provider"));
    if provider.is_empty() || !is_bounded_chars(provider, 64) {
        return Err(CredentialError::InvalidProvider);
    }
    let endpoint = trim_pasted(entry_text(entry, "endpoint"));
    if has_disallowed_control_with_options(endpoint, false) || !valid_endpoint(endpoint) {
        return Err(CredentialError::InvalidEndpoint);
    }
    let model = trim_pasted(entry_text(entry, "model"));
    if model.is_empty() || has_disallowed_control_with_options(model, false) {
        return Err(CredentialError::InvalidModel);
    }
    if !valid_secret(trim_pasted(entry_text(entry, "token"))) {
        return Err(CredentialError::InvalidToken);
    }
    Ok(())
}

/// Written as `{"profiles": {...}}`: one shape for any number of providers, which `load_ai_config` reads the same as a top-level entry.
fn ai_document(entries: AiEntries) -> Result<Option<Value>, CredentialError> {
    if entries.is_empty() {
        return Ok(None);
    }
    if entries.len() > MAX_AI_PROFILES {
        return Err(CredentialError::TooManyProfiles);
    }
    let mut profiles = Map::new();
    for (provider, mut entry) in entries {
        validate_ai_entry(&entry)?;
        entry.remove("provider");
        profiles.insert(provider, Value::Object(entry));
    }
    let mut document = Map::new();
    document.insert("profiles".into(), Value::Object(profiles));
    Ok(Some(Value::Object(document)))
}

fn ai_status(document: &Map<String, Value>) -> Result<Vec<AiCredentialStatus>, CredentialError> {
    let entries = ai_entries(document)?;
    if entries.len() > MAX_AI_PROFILES {
        return Err(CredentialError::Existing);
    }
    let mut status = Vec::with_capacity(entries.len());
    for (provider, entry) in &entries {
        validate_ai_entry(entry).map_err(|_| CredentialError::Existing)?;
        let endpoint = trim_pasted(entry_text(entry, "endpoint"));
        let mut model = trim_pasted(entry_text(entry, "model"));
        // 偏好读出时已把火山方舟的下线模型换成接替模型，online provider 读这个文件时也照同一张表换（`load_ai_config`），这里报给设置页的绑定跟着换，否则设置页会提示凭据与上方设置不一致。文件本身等下一次保存才改写。
        if provider == "volcengine" {
            model = volcengine_successor_model(endpoint, model).unwrap_or(model);
        }
        status.push(AiCredentialStatus {
            provider: provider.clone(),
            endpoint: endpoint.to_owned(),
            model: model.to_owned(),
        });
    }
    Ok(status)
}

fn tencent_status(
    document: &Map<String, Value>,
) -> Result<TencentCredentialStatus, CredentialError> {
    for key in ["secret_id", "secret_key"] {
        if !valid_secret(trim_pasted(entry_text(document, key))) {
            return Err(CredentialError::Existing);
        }
    }
    let region = match document.get("region") {
        None => "",
        Some(Value::String(region)) if valid_region(region) => region,
        Some(_) => return Err(CredentialError::Existing),
    };
    Ok(TencentCredentialStatus {
        region: if region.is_empty() {
            "ap-guangzhou"
        } else {
            region
        }
        .to_owned(),
    })
}

fn valid_region(region: &str) -> bool {
    region.len() <= 64
        && region
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
}

pub(crate) fn status_in(directory: &Path) -> Result<ProviderCredentialStatus, CredentialError> {
    let (ai, ai_invalid) = match read_private(&directory.join(AI_FILE)) {
        Ok(None) => (Vec::new(), false),
        Ok(Some(document)) => match ai_status(&document) {
            Ok(ai) => (ai, false),
            Err(_) => (Vec::new(), true),
        },
        Err(CredentialError::Existing) => (Vec::new(), true),
        Err(error) => return Err(error),
    };
    let (tencent, tencent_invalid) = match read_private(&directory.join(TENCENT_FILE)) {
        Ok(None) => (None, false),
        Ok(Some(document)) => match tencent_status(&document) {
            Ok(tencent) => (Some(tencent), false),
            Err(_) => (None, true),
        },
        Err(CredentialError::Existing) => (None, true),
        Err(error) => return Err(error),
    };
    let (voice_asr, voice_polish, voice_invalid) = match read_private(&directory.join(VOICE_FILE)) {
        Ok(None) => (Vec::new(), Vec::new(), false),
        Ok(Some(document)) => match voice_status(&document) {
            Ok((asr, polish)) => (asr, polish, false),
            Err(_) => (Vec::new(), Vec::new(), true),
        },
        Err(CredentialError::Existing) => (Vec::new(), Vec::new(), true),
        Err(error) => return Err(error),
    };
    Ok(ProviderCredentialStatus {
        ai,
        ai_invalid,
        tencent,
        tencent_invalid,
        voice_asr,
        voice_polish,
        voice_invalid,
    })
}

/// The voice provider's `provider_id`: ASCII, compared case-insensitively.
fn voice_provider_id(value: &str) -> Option<String> {
    value.is_ascii().then(|| value.to_ascii_lowercase())
}

/// Voice entries of one kind keyed by provider, and which of them sits in the `asr` / `polish` slot rather than under `<kind>_profiles`.
struct VoiceEntries {
    default: Option<String>,
    entries: BTreeMap<String, Map<String, Value>>,
}

fn voice_entries(
    document: &Map<String, Value>,
    kind: VoiceKind,
) -> Result<VoiceEntries, CredentialError> {
    let mut entries = BTreeMap::new();
    let mut default = None;
    match document.get(kind.key()) {
        None => {}
        Some(Value::Object(entry)) => {
            let provider = entry
                .get("provider")
                .and_then(Value::as_str)
                .and_then(voice_provider_id)
                .ok_or(CredentialError::Existing)?;
            let mut entry = entry.clone();
            entry.insert("provider".into(), Value::String(provider.clone()));
            entries.insert(provider.clone(), entry);
            default = Some(provider);
        }
        Some(_) => return Err(CredentialError::Existing),
    }
    match document.get(&format!("{}_profiles", kind.key())) {
        None => {}
        Some(Value::Object(profiles)) => {
            for (provider, entry) in profiles {
                let provider = voice_provider_id(provider).ok_or(CredentialError::Existing)?;
                let Value::Object(entry) = entry else {
                    return Err(CredentialError::Existing);
                };
                if entries.contains_key(&provider) {
                    return Err(CredentialError::Existing);
                }
                let mut entry = entry.clone();
                entry.insert("provider".into(), Value::String(provider.clone()));
                entries.insert(provider, entry);
            }
        }
        Some(_) => return Err(CredentialError::Existing),
    }
    Ok(VoiceEntries { default, entries })
}

/// The voice provider's `normalize_doubao_auth_mode`.
fn doubao_auth_mode(entry: &Map<String, Value>) -> &'static str {
    match entry
        .get("doubao_auth_mode")
        .and_then(Value::as_str)
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("api_key") => "api_key",
        Some("legacy") => "legacy",
        // An absent or empty mode is the single API key, whatever else the entry carries.
        _ => "api_key",
    }
}

fn doubao_field_ok(value: &str) -> bool {
    value.len() <= MAX_DOUBAO_FIELD && is_ascii_graphic(value)
}

/// 腾讯混元条目：三项凭据由设置页写入 `voice-provider.json`，和别的识别服务同一份文件。
fn is_tencent_asr_entry(kind: VoiceKind, entry: &Map<String, Value>) -> bool {
    kind == VoiceKind::Asr && entry_text(entry, "provider") == "tencent"
}

/// 腾讯签名器只接受空地址、官方基地址和末尾带一个斜杠的官方基地址。
fn valid_tencent_endpoint(endpoint: &str) -> bool {
    endpoint.is_empty()
        || endpoint == DEFAULT_ENDPOINT
        || endpoint.strip_suffix('/') == Some(DEFAULT_ENDPOINT)
}

/// 腾讯条目的三项凭据与可选地址、模型；任何一项不合法都让整个语音文件失效。
fn validate_tencent_entry(entry: &Map<String, Value>) -> Result<(), CredentialError> {
    for key in ["app_id", "secret_id"] {
        if entry.get(key).is_some_and(|value| !value.is_string()) {
            return Err(CredentialError::Existing);
        }
    }
    let app_id = trim_tencent(entry_text(entry, "app_id"));
    if !msime_client_core::preferences::valid_tencent_app_id(app_id, false) {
        return Err(CredentialError::InvalidSecret);
    }
    let secret_id = trim_tencent(entry_text(entry, "secret_id"));
    if !msime_client_core::preferences::valid_tencent_secret_id(secret_id, false) {
        return Err(CredentialError::InvalidSecret);
    }
    let endpoint = trim_tencent(entry_text(entry, "endpoint"));
    if !valid_tencent_endpoint(endpoint) {
        return Err(CredentialError::InvalidEndpoint);
    }
    let model = trim_tencent(entry_text(entry, "model"));
    if !valid_model(model) {
        return Err(CredentialError::InvalidModel);
    }
    let token = trim_tencent(entry_text(entry, "token"));
    // 与 Python 私有配置同义：SecretKey 要是可见 ASCII，且同样拒绝 `FAKESECRET_` 和掩码占位。
    if !valid_secret_key(token) || !valid_secret(token) {
        return Err(CredentialError::InvalidToken);
    }
    Ok(())
}

/// Whether `entry` is the provider's on-device recognition entry, which `load_config` accepts without a credential.
fn is_local_asr_entry(kind: VoiceKind, entry: &Map<String, Value>) -> bool {
    kind == VoiceKind::Asr && entry_text(entry, "provider") == LOCAL_ASR_PROVIDER
}

/// The checks the voice provider's `load_config` applies to each entry, with its defaults for an absent endpoint or model.
fn validate_voice_entry(
    kind: VoiceKind,
    entry: &Map<String, Value>,
) -> Result<(), CredentialError> {
    if is_local_asr_entry(kind, entry) {
        // Nothing to authenticate and no endpoint: the provider takes the model from each request.
        return Ok(());
    }
    let provider = entry_text(entry, "provider");
    if !kind.providers().contains(&provider) {
        return Err(CredentialError::InvalidProvider);
    }
    for key in ["endpoint", "model", "app_key", "resource_id"] {
        if entry.get(key).is_some_and(|value| !value.is_string()) {
            return Err(CredentialError::Existing);
        }
    }
    let endpoint = trim_pasted(entry_text(entry, "endpoint"));
    let model = trim_pasted(entry_text(entry, "model"));
    if has_disallowed_control_with_options(endpoint, false)
        || has_disallowed_control_with_options(model, false)
    {
        return Err(CredentialError::InvalidEndpoint);
    }
    if is_tencent_asr_entry(kind, entry) {
        validate_tencent_entry(entry)?;
        return Ok(());
    }
    let doubao = kind == VoiceKind::Asr && provider == "doubao";
    if !endpoint.is_empty() {
        let scheme = if doubao { "wss" } else { "https" };
        let valid = Url::parse(endpoint).is_ok_and(|url| {
            url.scheme() == scheme
                && url.host_str().is_some_and(|host| !host.is_empty())
                && url.username().is_empty()
                && url.password().is_none()
                && url.fragment().is_none()
        });
        if !valid {
            return Err(CredentialError::InvalidEndpoint);
        }
    }
    if doubao {
        let app_key = trim_pasted(entry_text(entry, "app_key"));
        let resource_id = match entry.get("resource_id") {
            Some(_) => trim_pasted(entry_text(entry, "resource_id")),
            None => DOUBAO_DEFAULT_RESOURCE,
        };
        if !doubao_field_ok(model) || !doubao_field_ok(resource_id) || resource_id.is_empty() {
            return Err(CredentialError::InvalidModel);
        }
        if !doubao_field_ok(app_key)
            || app_key.starts_with('<')
            || app_key.starts_with("FAKESECRET_")
        {
            return Err(CredentialError::InvalidSecret);
        }
        if doubao_auth_mode(entry) == "legacy" && app_key.is_empty() {
            return Err(CredentialError::TokenRequired);
        }
    }
    if !valid_secret(trim_pasted(entry_text(entry, "token"))) {
        return Err(CredentialError::InvalidToken);
    }
    Ok(())
}

fn voice_status_of(
    kind: VoiceKind,
    entries: &VoiceEntries,
) -> Result<Vec<VoiceCredentialStatus>, CredentialError> {
    if entries.entries.len() > kind.max_entries() {
        return Err(CredentialError::Existing);
    }
    let mut status = Vec::with_capacity(entries.entries.len());
    for (provider, entry) in &entries.entries {
        validate_voice_entry(kind, entry).map_err(|_| CredentialError::Existing)?;
        // Not a credential: the settings page has nothing to show or clear for it.
        if is_local_asr_entry(kind, entry) {
            continue;
        }
        let doubao = kind == VoiceKind::Asr && provider == "doubao";
        status.push(VoiceCredentialStatus {
            provider: provider.clone(),
            model: trim_pasted(entry_text(entry, "model")).to_owned(),
            endpoint: trim_pasted(entry_text(entry, "endpoint")).to_owned(),
            resource_id: doubao.then(|| match entry.get("resource_id") {
                Some(_) => trim_pasted(entry_text(entry, "resource_id")).to_owned(),
                None => DOUBAO_DEFAULT_RESOURCE.to_owned(),
            }),
            auth_mode: doubao.then(|| doubao_auth_mode(entry).to_owned()),
        });
    }
    Ok(status)
}

type VoiceStatusPair = (Vec<VoiceCredentialStatus>, Vec<VoiceCredentialStatus>);

fn voice_status(document: &Map<String, Value>) -> Result<VoiceStatusPair, CredentialError> {
    let asr = voice_entries(document, VoiceKind::Asr)?;
    let polish = voice_entries(document, VoiceKind::Polish)?;
    // `load_config` needs a recognition or a polishing entry; either alone is a file it accepts.
    if asr.default.is_none() && polish.default.is_none() {
        return Err(CredentialError::Existing);
    }
    Ok((
        voice_status_of(VoiceKind::Asr, &asr)?,
        voice_status_of(VoiceKind::Polish, &polish)?,
    ))
}

/// Lay one kind's entries out the way `load_config` requires: one in the `asr` / `polish` slot, keeping the one that was there, and the rest under `<kind>_profiles`.
fn place_voice_entries(
    document: &mut Map<String, Value>,
    kind: VoiceKind,
    voice: VoiceEntries,
) -> Result<(), CredentialError> {
    let profiles_key = format!("{}_profiles", kind.key());
    document.remove(kind.key());
    document.remove(&profiles_key);
    if voice.entries.len() > kind.max_entries() {
        return Err(CredentialError::TooManyProfiles);
    }
    let default = voice
        .default
        .filter(|provider| voice.entries.contains_key(provider))
        .or_else(|| voice.entries.keys().next().cloned());
    let mut profiles = Map::new();
    for (provider, mut entry) in voice.entries {
        validate_voice_entry(kind, &entry)?;
        if Some(&provider) == default.as_ref() {
            document.insert(kind.key().into(), Value::Object(entry));
        } else {
            entry.remove("provider");
            profiles.insert(provider, Value::Object(entry));
        }
    }
    if !profiles.is_empty() {
        document.insert(profiles_key, Value::Object(profiles));
    }
    Ok(())
}

/// Store one voice credential, keyed by provider and bound to the model the settings page shows: the provider only uses an entry whose model matches the request's.
pub(crate) fn save_voice_in(
    directory: &Path,
    credential: &VoiceCredential<'_>,
) -> Result<(), CredentialError> {
    let _guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    let path = directory.join(VOICE_FILE);
    let mut document = read_private(&path)?.unwrap_or_default();
    let kind = credential.kind;
    let mut voice = voice_entries(&document, kind)?;
    let provider = voice_provider_id(trim_pasted(credential.provider))
        .ok_or(CredentialError::InvalidProvider)?;
    // 本地识别没有凭据可存。腾讯云走下面的三项字段，不在这里拒绝。
    if !kind.providers().contains(&provider.as_str()) {
        return Err(CredentialError::InvalidProvider);
    }
    let mut entry = voice.entries.remove(&provider).unwrap_or_default();
    entry.insert("provider".into(), Value::String(provider.clone()));
    if provider == "tencent" {
        let app_id = tencent_kept_field(credential.app_id, &entry, "app_id");
        let secret_id = tencent_kept_field(credential.secret_id, &entry, "secret_id");
        let token = tencent_kept_field(credential.token, &entry, "token");
        if app_id.is_empty() || secret_id.is_empty() || token.is_empty() {
            return Err(CredentialError::TokenRequired);
        }
        entry.insert("app_id".into(), Value::String(app_id));
        entry.insert("secret_id".into(), Value::String(secret_id));
        entry.insert("token".into(), Value::String(token));
        for (key, value) in [
            ("endpoint", credential.endpoint),
            ("model", credential.model),
        ] {
            let value = trim_tencent(value);
            if value.is_empty() {
                entry.remove(key);
            } else {
                entry.insert(key.into(), Value::String(value.to_owned()));
            }
        }
        for key in ["app_key", "resource_id", "doubao_auth_mode"] {
            entry.remove(key);
        }
    } else {
        let token = match credential.token.map(trim_pasted) {
            Some(token) => token.to_owned(),
            None => trim_pasted(entry_text(&entry, "token")).to_owned(),
        };
        if token.is_empty() {
            return Err(CredentialError::TokenRequired);
        }
        entry.insert("token".into(), Value::String(token));
        for (key, value) in [
            ("endpoint", credential.endpoint),
            ("model", credential.model),
        ] {
            let value = trim_pasted(value);
            if value.is_empty() {
                entry.remove(key);
            } else {
                entry.insert(key.into(), Value::String(value.to_owned()));
            }
        }
        if kind == VoiceKind::Asr && provider == "doubao" {
            let mode = if credential.auth_mode == "legacy" {
                "legacy"
            } else {
                "api_key"
            };
            entry.insert("doubao_auth_mode".into(), Value::String(mode.into()));
            if mode == "legacy" {
                if let Some(app_key) = credential.app_key.map(trim_pasted) {
                    entry.insert("app_key".into(), Value::String(app_key.to_owned()));
                }
            } else {
                entry.remove("app_key");
            }
            let resource_id = trim_pasted(credential.resource_id);
            if resource_id.is_empty() {
                entry.remove("resource_id");
            } else {
                entry.insert("resource_id".into(), Value::String(resource_id.to_owned()));
            }
        } else {
            for key in ["app_key", "resource_id", "doubao_auth_mode"] {
                entry.remove(key);
            }
        }
    }
    validate_voice_entry(kind, &entry)?;
    voice.entries.insert(provider, entry);
    place_voice_entries(&mut document, kind, voice).map_err(|error| match error {
        CredentialError::TooManyProfiles => error,
        _ => CredentialError::Existing,
    })?;
    // The other kind is carried over untouched, but it still has to pass: the provider rejects the whole file for one bad entry.
    let other = match kind {
        VoiceKind::Asr => VoiceKind::Polish,
        VoiceKind::Polish => VoiceKind::Asr,
    };
    voice_status_of(other, &voice_entries(&document, other)?)
        .map_err(|_| CredentialError::Existing)?;
    write_private(&path, Some(&Value::Object(document)))
}

/// 删除一项语音凭据。识别与润色可各自单独删除（provider 接受只含识别或只含润色的文件），最后一项删完时删除文件。
pub(crate) fn clear_voice_in(
    directory: &Path,
    kind: VoiceKind,
    provider: &str,
) -> Result<(), CredentialError> {
    let _guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    let path = directory.join(VOICE_FILE);
    let Some(mut document) = read_private(&path)? else {
        return Ok(());
    };
    let mut voice = voice_entries(&document, kind)?;
    let provider =
        voice_provider_id(trim_pasted(provider)).ok_or(CredentialError::InvalidProvider)?;
    if voice.entries.remove(&provider).is_none() {
        return Ok(());
    }
    place_voice_entries(&mut document, kind, voice).map_err(|_| CredentialError::Existing)?;
    if !document.contains_key("asr") && !document.contains_key("polish") {
        return write_private(&path, None);
    }
    write_private(&path, Some(&Value::Object(document)))
}

/// Enable the voice socket unit, clearing a failed earlier start so the next connection tries again. The unit is never disabled from here: without any credential the service still serves on-device recognition, and `msime-linux-setup` enables it for that reason.
pub(crate) fn enable_voice_service() -> bool {
    let systemctl = |arguments: &[&str]| {
        std::process::Command::new("systemctl")
            .arg("--user")
            .args(arguments)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    };
    // 单元名随本安装包所属的版本（full 是 msime-linux-voice.*），只启用本版本的语音服务。
    let identity = msime_client_core::edition::Edition::linux_package_identity_or_full();
    let _ = systemctl(&["reset-failed", identity.user_unit("voice.service").as_str()]);
    systemctl(&[
        "enable",
        "--now",
        identity.user_unit("voice.socket").as_str(),
    ])
}

/// Store the credential for `provider`, bound to `endpoint` and `model`. A `None` token keeps the stored one, so the user can rebind an endpoint or model without pasting the key again.
pub(crate) fn save_ai_in(
    directory: &Path,
    provider: &str,
    endpoint: &str,
    model: &str,
    token: Option<&str>,
) -> Result<(), CredentialError> {
    let _guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    let path = directory.join(AI_FILE);
    let mut entries = match read_private(&path)? {
        Some(document) => ai_entries(&document)?,
        None => AiEntries::new(),
    };
    let provider = trim_pasted(provider);
    let token = match token.map(trim_pasted) {
        Some(token) => token.to_owned(),
        None => entries
            .get(provider)
            .map(|entry| trim_pasted(entry_text(entry, "token")).to_owned())
            .filter(|token| !token.is_empty())
            .ok_or(CredentialError::TokenRequired)?,
    };
    let mut entry = entries.remove(provider).unwrap_or_default();
    entry.insert("provider".into(), Value::String(provider.to_owned()));
    entry.insert(
        "endpoint".into(),
        Value::String(trim_pasted(endpoint).to_owned()),
    );
    entry.insert("model".into(), Value::String(trim_pasted(model).to_owned()));
    entry.insert("token".into(), Value::String(token));
    // Validate the new entry on its own first so the error names what the user just typed rather than an older profile.
    validate_ai_entry(&entry)?;
    entries.insert(provider.to_owned(), entry);
    let document = ai_document(entries).map_err(|error| match error {
        CredentialError::TooManyProfiles => error,
        _ => CredentialError::Existing,
    })?;
    write_private(&path, document.as_ref())
}

pub(crate) fn clear_ai_in(directory: &Path, provider: &str) -> Result<(), CredentialError> {
    let _guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    let path = directory.join(AI_FILE);
    let Some(document) = read_private(&path)? else {
        return Ok(());
    };
    let mut entries = ai_entries(&document)?;
    if entries.remove(trim_pasted(provider)).is_none() {
        return Ok(());
    }
    let document = ai_document(entries).map_err(|_| CredentialError::Existing)?;
    write_private(&path, document.as_ref())
}

/// Store the Tencent Cloud credential. `None` for either secret keeps the stored value, so the region can change without re-entering both.
pub(crate) fn save_tencent_in(
    directory: &Path,
    secret_id: Option<&str>,
    secret_key: Option<&str>,
    region: &str,
) -> Result<(), CredentialError> {
    let _guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    let path = directory.join(TENCENT_FILE);
    let mut document = read_private(&path)?.unwrap_or_default();
    for (key, value) in [("secret_id", secret_id), ("secret_key", secret_key)] {
        let value = match value.map(trim_pasted) {
            Some(value) => value.to_owned(),
            None => trim_pasted(entry_text(&document, key)).to_owned(),
        };
        if value.is_empty() {
            return Err(CredentialError::TokenRequired);
        }
        if !valid_secret(&value) {
            return Err(CredentialError::InvalidSecret);
        }
        document.insert(key.into(), Value::String(value));
    }
    let region = region.trim();
    if !valid_region(region) {
        return Err(CredentialError::InvalidRegion);
    }
    if region.is_empty() {
        document.remove("region");
    } else {
        document.insert("region".into(), Value::String(region.to_owned()));
    }
    write_private(&path, Some(&Value::Object(document)))
}

pub(crate) fn clear_tencent_in(directory: &Path) -> Result<(), CredentialError> {
    let _guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    let path = directory.join(TENCENT_FILE);
    // Refuse to delete a file this host would not have written; the user put it there.
    read_private(&path)?;
    write_private(&path, None)
}

async fn run<T, F>(operation: F) -> Result<T, crate::CommandError>
where
    T: Send + 'static,
    F: FnOnce(&Path) -> Result<T, CredentialError> + Send + 'static,
{
    tauri::async_runtime::spawn_blocking(move || {
        let directory = config_directory()?;
        operation(&directory)
    })
    .await
    .map_err(|_| crate::CommandError {
        code: "provider_credentials_storage",
    })?
    .map_err(|error| crate::CommandError { code: error.code() })
}

#[tauri::command]
pub async fn provider_credentials_status() -> Result<ProviderCredentialStatus, crate::CommandError>
{
    run(status_in).await
}

#[tauri::command]
pub async fn save_ai_provider_credential(
    provider: String,
    endpoint: String,
    model: String,
    token: Option<String>,
) -> Result<ProviderCredentialStatus, crate::CommandError> {
    run(move |directory| {
        save_ai_in(directory, &provider, &endpoint, &model, token.as_deref())?;
        status_in(directory)
    })
    .await
}

#[tauri::command]
pub async fn clear_ai_provider_credential(
    provider: String,
) -> Result<ProviderCredentialStatus, crate::CommandError> {
    run(move |directory| {
        clear_ai_in(directory, &provider)?;
        status_in(directory)
    })
    .await
}

#[tauri::command]
pub async fn save_tencent_provider_credential(
    secret_id: Option<String>,
    secret_key: Option<String>,
    region: String,
) -> Result<ProviderCredentialStatus, crate::CommandError> {
    run(move |directory| {
        save_tencent_in(
            directory,
            secret_id.as_deref(),
            secret_key.as_deref(),
            &region,
        )?;
        status_in(directory)
    })
    .await
}

#[tauri::command]
pub async fn clear_tencent_provider_credential(
) -> Result<ProviderCredentialStatus, crate::CommandError> {
    run(|directory| {
        clear_tencent_in(directory)?;
        status_in(directory)
    })
    .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn save_voice_provider_credential(
    kind: String,
    provider: String,
    endpoint: String,
    model: String,
    token: Option<String>,
    app_key: Option<String>,
    app_id: Option<String>,
    secret_id: Option<String>,
    resource_id: String,
    auth_mode: String,
) -> Result<VoiceSaveResponse, crate::CommandError> {
    run(move |directory| {
        save_voice_in(
            directory,
            &VoiceCredential {
                kind: VoiceKind::parse(&kind)?,
                provider: &provider,
                endpoint: &endpoint,
                model: &model,
                token: token.as_deref(),
                app_key: app_key.as_deref(),
                app_id: app_id.as_deref(),
                secret_id: secret_id.as_deref(),
                resource_id: &resource_id,
                auth_mode: &auth_mode,
            },
        )?;
        let service_updated = enable_voice_service();
        Ok(VoiceSaveResponse {
            status: status_in(directory)?,
            service_updated,
        })
    })
    .await
}

#[tauri::command]
pub async fn clear_voice_provider_credential(
    kind: String,
    provider: String,
) -> Result<VoiceSaveResponse, crate::CommandError> {
    run(move |directory| {
        clear_voice_in(directory, VoiceKind::parse(&kind)?, &provider)?;
        Ok(VoiceSaveResponse {
            status: status_in(directory)?,
            service_updated: true,
        })
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn directory() -> tempfile::TempDir {
        tempfile::tempdir().unwrap()
    }

    fn read(path: &Path) -> Value {
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    }

    #[test]
    fn saves_an_owner_only_ai_profile_the_provider_reads() {
        let temp = directory();
        let root = temp.path().join("msime-client");
        save_ai_in(
            &root,
            "deepseek",
            " https://api.deepseek.com/chat/completions ",
            "deepseek-chat",
            Some(" sk-abc\n"),
        )
        .unwrap();
        let path = root.join(AI_FILE);
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            std::fs::metadata(&root).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(
            read(&path),
            serde_json::json!({"profiles": {"deepseek": {
                "endpoint": "https://api.deepseek.com/chat/completions",
                "model": "deepseek-chat",
                "token": "sk-abc"
            }}})
        );
        let status = status_in(&root).unwrap();
        assert_eq!(
            status.ai,
            vec![AiCredentialStatus {
                provider: "deepseek".into(),
                endpoint: "https://api.deepseek.com/chat/completions".into(),
                model: "deepseek-chat".into(),
            }]
        );
        assert!(!status.ai_invalid && status.tencent.is_none());
    }

    #[test]
    fn reports_a_retired_ark_model_binding_as_its_successor() {
        let temp = directory();
        let root = temp.path().join("msime-client");
        let ark = "https://ark.cn-beijing.volces.com/api/v3/chat/completions";
        save_ai_in(
            &root,
            "volcengine",
            ark,
            "doubao-seed-1.6-flash",
            Some("ark-key"),
        )
        .unwrap();
        save_ai_in(
            &root,
            "custom",
            "https://gateway.example/v1/chat/completions",
            "doubao-seed-1.6",
            Some("gateway-key"),
        )
        .unwrap();
        let status = status_in(&root).unwrap();
        // 偏好里同一个旧名字读出来是 mini，设置页拿这里的绑定去比，两边一致才不会提示要重新保存。
        assert_eq!(
            status.ai,
            vec![
                AiCredentialStatus {
                    provider: "custom".into(),
                    endpoint: "https://gateway.example/v1/chat/completions".into(),
                    model: "doubao-seed-1.6".into(),
                },
                AiCredentialStatus {
                    provider: "volcengine".into(),
                    endpoint: ark.into(),
                    model: "doubao-seed-2-0-mini-260428".into(),
                },
            ]
        );
        // 只改报给设置页的值，文件等用户下一次保存才改写，密钥原样留着。
        let document = read(&root.join(AI_FILE));
        assert_eq!(
            document["profiles"]["volcengine"]["model"],
            "doubao-seed-1.6-flash"
        );
        assert_eq!(document["profiles"]["volcengine"]["token"], "ark-key");
    }

    #[test]
    fn keeps_the_token_when_rebinding_and_folds_a_top_level_entry() {
        let temp = directory();
        let root = temp.path();
        let path = root.join(AI_FILE);
        std::fs::write(
            &path,
            r#"{"provider":"openai","endpoint":"https://api.openai.com/v1/chat/completions","model":"gpt-4o","token":"sk-old","note":"mine"}"#,
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        save_ai_in(
            root,
            "openai",
            "https://api.openai.com/v1/chat/completions",
            "gpt-4.1",
            None,
        )
        .unwrap();
        save_ai_in(
            root,
            "kimi",
            "https://api.moonshot.cn/v1/chat/completions",
            "kimi-k2",
            Some("sk-kimi"),
        )
        .unwrap();
        let document = read(&path);
        assert_eq!(document["profiles"]["openai"]["token"], "sk-old");
        assert_eq!(document["profiles"]["openai"]["model"], "gpt-4.1");
        assert_eq!(document["profiles"]["openai"]["note"], "mine");
        assert_eq!(document["profiles"]["kimi"]["token"], "sk-kimi");
        assert!(document.get("provider").is_none());
        clear_ai_in(root, "openai").unwrap();
        clear_ai_in(root, "kimi").unwrap();
        assert!(!path.exists());
    }

    #[test]
    fn rejects_what_the_provider_would_refuse() {
        let temp = directory();
        let root = temp.path();
        let save = |endpoint: &str, model: &str, token: Option<&str>| {
            save_ai_in(root, "openai", endpoint, model, token)
        };
        let endpoint = "https://api.openai.com/v1/chat/completions";
        assert_eq!(
            save("http://api.openai.com/v1", "m", Some("sk")),
            Err(CredentialError::InvalidEndpoint)
        );
        assert_eq!(
            save("https://user:pass@api.openai.com/v1", "m", Some("sk")),
            Err(CredentialError::InvalidEndpoint)
        );
        assert_eq!(
            save("https://api.openai.com/v1#x", "m", Some("sk")),
            Err(CredentialError::InvalidEndpoint)
        );
        assert_eq!(
            save(endpoint, " ", Some("sk")),
            Err(CredentialError::InvalidModel)
        );
        assert_eq!(
            save(endpoint, "m", Some("sk key")),
            Err(CredentialError::InvalidToken)
        );
        assert_eq!(
            save(endpoint, "m", Some("<token>")),
            Err(CredentialError::InvalidToken)
        );
        assert_eq!(
            save(endpoint, "m", Some("FAKESECRET_x")),
            Err(CredentialError::InvalidToken)
        );
        assert_eq!(
            save(endpoint, "m", Some("密钥")),
            Err(CredentialError::InvalidToken)
        );
        assert_eq!(
            save(endpoint, "m", None),
            Err(CredentialError::TokenRequired)
        );
        assert_eq!(
            save_ai_in(root, "", endpoint, "m", Some("sk")),
            Err(CredentialError::InvalidProvider)
        );
        assert!(!root.join(AI_FILE).exists());
    }

    #[test]
    fn accepts_cleartext_only_for_local_network_endpoints() {
        let temp = directory();
        let root = temp.path();
        assert_eq!(
            save_ai_in(root, "openai", "http://8.8.8.8/v1", "m", Some("sk")),
            Err(CredentialError::InvalidEndpoint)
        );
        assert!(!root.join(AI_FILE).exists());
        save_ai_in(
            root,
            "openai",
            "http://192.168.1.20:1234/v1/chat/completions",
            "m",
            Some("sk"),
        )
        .unwrap();
        let document = read(&root.join(AI_FILE));
        assert_eq!(
            document["profiles"]["openai"]["endpoint"],
            "http://192.168.1.20:1234/v1/chat/completions"
        );
    }

    #[test]
    fn leaves_a_file_it_did_not_write_alone() {
        let temp = directory();
        let root = temp.path();
        let path = root.join(AI_FILE);
        std::fs::write(&path, r#"{"provider":"openai"}"#).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            save_ai_in(root, "openai", "https://a.example/v1", "m", Some("sk")),
            Err(CredentialError::Existing)
        );
        assert!(status_in(root).unwrap().ai_invalid);
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        // Owner-only now, but the entry has no token: the provider refuses the whole file, and so does the status.
        assert!(status_in(root).unwrap().ai_invalid);
        assert_eq!(
            save_ai_in(root, "kimi", "https://a.example/v1", "m", Some("sk")),
            Err(CredentialError::Existing)
        );
        // Saving the broken provider itself repairs it.
        save_ai_in(root, "openai", "https://a.example/v1", "m", Some("sk")).unwrap();
        assert!(!status_in(root).unwrap().ai_invalid);

        let link = root.join(TENCENT_FILE);
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(status_in(root).unwrap().tencent_invalid);
        assert_eq!(clear_tencent_in(root), Err(CredentialError::Existing));
        assert!(link.exists());
    }

    #[test]
    fn rejects_a_symlinked_storage_ancestor_before_saving() {
        let outside = tempfile::tempdir().unwrap();
        let parent = tempfile::tempdir().unwrap();
        let real = parent.path().join("real");
        std::fs::create_dir(&real).unwrap();
        let linked = real.join("linked");
        msime_path_trust::untrusted_symlink(outside.path(), &linked).unwrap();

        assert_eq!(
            save_ai_in(
                &linked.join("state"),
                "openai",
                "https://a.example/v1",
                "model",
                Some("synthetic-token"),
            ),
            Err(CredentialError::Storage)
        );
        assert!(!outside.path().join("state").exists());
    }

    #[test]
    fn saves_and_clears_the_tencent_credential() {
        let temp = directory();
        let root = temp.path();
        assert_eq!(
            save_tencent_in(root, None, Some("key"), ""),
            Err(CredentialError::TokenRequired)
        );
        assert_eq!(
            save_tencent_in(root, Some("id"), Some("key"), "AP-Beijing"),
            Err(CredentialError::InvalidRegion)
        );
        assert_eq!(
            save_tencent_in(root, Some("id with space"), Some("key"), ""),
            Err(CredentialError::InvalidSecret)
        );
        save_tencent_in(root, Some(" AKIDexample "), Some("secret"), "").unwrap();
        assert_eq!(
            status_in(root).unwrap().tencent,
            Some(TencentCredentialStatus {
                region: "ap-guangzhou".into()
            })
        );
        save_tencent_in(root, None, None, "ap-shanghai").unwrap();
        let path = root.join(TENCENT_FILE);
        assert_eq!(
            read(&path),
            serde_json::json!({"secret_id": "AKIDexample", "secret_key": "secret", "region": "ap-shanghai"})
        );
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        clear_tencent_in(root).unwrap();
        assert!(!path.exists());
        assert_eq!(status_in(root).unwrap().tencent, None);
    }

    fn voice<'a>(
        kind: VoiceKind,
        provider: &'a str,
        model: &'a str,
        token: Option<&'a str>,
    ) -> VoiceCredential<'a> {
        VoiceCredential {
            kind,
            provider,
            endpoint: "",
            model,
            token,
            app_key: None,
            app_id: None,
            secret_id: None,
            resource_id: "",
            auth_mode: "",
        }
    }

    #[test]
    fn saves_voice_entries_in_the_layout_the_voice_provider_requires() {
        let temp = directory();
        let root = temp.path();
        // On-device recognition has no credential to save.
        assert_eq!(
            save_voice_in(root, &voice(VoiceKind::Asr, "local", "", Some("sk"))),
            Err(CredentialError::InvalidProvider)
        );
        assert!(!root.join(VOICE_FILE).exists());
        save_voice_in(
            root,
            &voice(
                VoiceKind::Asr,
                "SiliconFlow",
                "FunAudioLLM/SenseVoiceSmall",
                Some(" sk-s "),
            ),
        )
        .unwrap();
        save_voice_in(root, &voice(VoiceKind::Asr, "openai", "", Some("sk-o"))).unwrap();
        save_voice_in(
            root,
            &voice(
                VoiceKind::Polish,
                "deepseek",
                "deepseek-v4-flash",
                Some("sk-p"),
            ),
        )
        .unwrap();
        let path = root.join(VOICE_FILE);
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            read(&path),
            serde_json::json!({
                "asr": {"provider": "siliconflow", "token": "sk-s", "model": "FunAudioLLM/SenseVoiceSmall"},
                "asr_profiles": {"openai": {"token": "sk-o"}},
                "polish": {"provider": "deepseek", "token": "sk-p", "model": "deepseek-v4-flash"}
            })
        );
        let status = status_in(root).unwrap();
        assert_eq!(status.voice_asr.len(), 2);
        assert_eq!(status.voice_polish[0].model, "deepseek-v4-flash");
        assert!(!status.voice_invalid);

        // Rebinding the model keeps the token.
        save_voice_in(
            root,
            &voice(VoiceKind::Asr, "siliconflow", "TeleAI/TeleSpeechASR", None),
        )
        .unwrap();
        assert_eq!(read(&path)["asr"]["token"], "sk-s");

        // Either kind can go on its own, as the provider accepts a file with only one; the last entry of all takes the file.
        clear_voice_in(root, VoiceKind::Asr, "siliconflow").unwrap();
        assert_eq!(read(&path)["asr"]["provider"], "openai");
        clear_voice_in(root, VoiceKind::Asr, "openai").unwrap();
        assert_eq!(
            read(&path),
            serde_json::json!({
                "polish": {"provider": "deepseek", "token": "sk-p", "model": "deepseek-v4-flash"}
            })
        );
        let status = status_in(root).unwrap();
        assert!(status.voice_asr.is_empty() && !status.voice_invalid);
        clear_voice_in(root, VoiceKind::Polish, "deepseek").unwrap();
        assert!(!path.exists());
        assert!(!status_in(root).unwrap().voice_invalid);
    }

    #[test]
    fn polishing_needs_no_recognition_credential() {
        let temp = directory();
        let root = temp.path();
        // A user on on-device recognition only has polishing to store.
        save_voice_in(
            root,
            &voice(VoiceKind::Polish, "deepseek", "", Some("sk-p")),
        )
        .unwrap();
        let path = root.join(VOICE_FILE);
        assert_eq!(
            read(&path),
            serde_json::json!({"polish": {"provider": "deepseek", "token": "sk-p"}})
        );
        let status = status_in(root).unwrap();
        assert!(status.voice_asr.is_empty() && !status.voice_invalid);
        assert_eq!(status.voice_polish[0].provider, "deepseek");

        // A hand-written `local` recognition entry is one the provider accepts: it is carried over, not reported as a credential.
        let mut document = read(&path);
        document["asr"] = serde_json::json!({"provider": "local"});
        write_private(&path, Some(&document)).unwrap();
        let status = status_in(root).unwrap();
        assert!(!status.voice_invalid && status.voice_asr.is_empty());
        save_voice_in(root, &voice(VoiceKind::Asr, "openai", "", Some("sk-o"))).unwrap();
        assert_eq!(read(&path)["asr"], serde_json::json!({"provider": "local"}));
        assert_eq!(read(&path)["asr_profiles"]["openai"]["token"], "sk-o");
        assert_eq!(status_in(root).unwrap().voice_asr.len(), 1);

        // A file with neither kind is not one the provider starts with.
        write_private(&path, Some(&serde_json::json!({}))).unwrap();
        assert!(status_in(root).unwrap().voice_invalid);
    }

    fn tencent_voice_entry() -> Value {
        serde_json::json!({
            "provider": "tencent",
            "app_id": "1259220000",
            "secret_id": "AKIDsyntheticSecretId",
            "token": "syntheticSecretKey",
            "endpoint": format!("{DEFAULT_ENDPOINT}/"),
            "model": "Hy-ASR-3.0-preview",
            "note": "手写字段"
        })
    }

    #[test]
    fn reads_tencent_voice_entries_in_the_main_and_profile_slots() {
        let temp = directory();
        let root = temp.path();
        let path = root.join(VOICE_FILE);
        let main = tencent_voice_entry();
        write_private(
            &path,
            Some(&serde_json::json!({
                "asr": main,
                "asr_profiles": {"openai": {"token": "sk-o"}}
            })),
        )
        .unwrap();
        let status = status_in(root).unwrap();
        assert!(!status.voice_invalid);
        let tencent = status
            .voice_asr
            .iter()
            .find(|entry| entry.provider == "tencent")
            .expect("腾讯主槽没有读出");
        assert_eq!(tencent.endpoint, format!("{DEFAULT_ENDPOINT}/"));
        assert_eq!(tencent.model, "Hy-ASR-3.0-preview");
        assert!(tencent.resource_id.is_none() && tencent.auth_mode.is_none());
        // 语音文件里的腾讯条目不是 TMT 的 tencent-provider.json。
        assert!(status.tencent.is_none());
        let serialized = serde_json::to_string(&status).unwrap();
        for private in [
            "1259220000",
            "AKIDsyntheticSecretId",
            "syntheticSecretKey",
            "note",
        ] {
            assert!(!serialized.contains(private), "{private}");
        }

        // README 的分槽写法：原来识别槽保留，腾讯只在 asr_profiles 下。
        let profile = serde_json::json!({
            "provider": "tencent",
            "app_id": "1259220000",
            "secret_id": "AKIDsyntheticSecretId",
            "token": "syntheticSecretKey"
        });
        write_private(
            &path,
            Some(&serde_json::json!({
                "asr": {"provider": "openai", "token": "sk-o"},
                "asr_profiles": {"tencent": profile}
            })),
        )
        .unwrap();
        let status = status_in(root).unwrap();
        assert!(!status.voice_invalid);
        let tencent = status
            .voice_asr
            .iter()
            .find(|entry| entry.provider == "tencent")
            .expect("腾讯分槽没有读出");
        assert_eq!(tencent.endpoint, "");
        assert_eq!(tencent.model, "");
        assert_eq!(status.voice_asr.len(), 2);
    }

    #[test]
    fn saving_other_voice_entries_keeps_tencent_private_fields_in_place() {
        let temp = directory();
        let root = temp.path();
        let path = root.join(VOICE_FILE);
        let main = tencent_voice_entry();
        write_private(
            &path,
            Some(&serde_json::json!({
                "asr": main.clone(),
                "asr_profiles": {"openai": {"token": "sk-o"}}
            })),
        )
        .unwrap();
        save_voice_in(
            root,
            &voice(VoiceKind::Asr, "siliconflow", "", Some("sk-s")),
        )
        .unwrap();
        save_voice_in(
            root,
            &voice(VoiceKind::Polish, "deepseek", "", Some("sk-p")),
        )
        .unwrap();
        let document = read(&path);
        // 腾讯仍在默认识别槽，私有字段（包括手写附加字段）逐项不变。
        assert_eq!(document["asr"], main);
        assert_eq!(document["asr_profiles"]["siliconflow"]["token"], "sk-s");
        assert_eq!(document["polish"]["provider"], "deepseek");

        // 分槽写法同样是默认识别服务之外的条目，写其他识别或润色都不能把它挤掉。
        let root = temp.path().join("profile");
        let path = root.join(VOICE_FILE);
        let profile = tencent_voice_entry();
        write_private(
            &path,
            Some(&serde_json::json!({
                "asr": {"provider": "openai", "token": "sk-o"},
                "asr_profiles": {"tencent": profile.clone()},
                "polish": {"provider": "deepseek", "token": "sk-p"}
            })),
        )
        .unwrap();
        save_voice_in(&root, &voice(VoiceKind::Asr, "openai", "gpt-4o-mini", None)).unwrap();
        save_voice_in(
            &root,
            &voice(VoiceKind::Polish, "deepseek", "deepseek-v4-flash", None),
        )
        .unwrap();
        let document = read(&path);
        // 分槽条目按既有布局不写 `provider`（`place_voice_entries` 会删掉它，读取时再补回），
        // 这里钉住的是三项凭据和手写附加字段逐项不变。
        let mut expected = profile.clone();
        expected.as_object_mut().unwrap().remove("provider");
        assert_eq!(document["asr_profiles"]["tencent"], expected);
        assert_eq!(document["asr"]["provider"], "openai");
        assert!(!status_in(&root).unwrap().voice_invalid);
    }

    #[test]
    fn rejects_a_bad_tencent_domain_without_echoing_its_private_fields() {
        let temp = directory();
        let root = temp.path();
        let path = root.join(VOICE_FILE);
        let mut entry = tencent_voice_entry();
        entry["endpoint"] = Value::String("wss://evil.example/asr/v2".into());
        write_private(&path, Some(&serde_json::json!({"asr": entry}))).unwrap();
        let status = status_in(root).unwrap();
        assert!(status.voice_invalid);
        assert!(status.voice_asr.is_empty());
        let serialized = serde_json::to_string(&status).unwrap();
        for private in [
            "evil.example",
            "1259220000",
            "AKIDsyntheticSecretId",
            "syntheticSecretKey",
        ] {
            assert!(!serialized.contains(private), "{private}");
        }
        // 不合法的文件不覆盖，也不让后续润色保存借机丢掉腾讯条目。
        let before = read(&path);
        assert_eq!(
            save_voice_in(
                root,
                &voice(VoiceKind::Polish, "deepseek", "", Some("sk-p"))
            ),
            Err(CredentialError::Existing)
        );
        assert_eq!(read(&path), before);
    }

    #[test]
    fn tencent_private_fields_follow_the_python_validation() {
        for (key, value, expected) in [
            ("app_id", "AKID1259220000", CredentialError::InvalidSecret),
            ("app_id", "1259 220000", CredentialError::InvalidSecret),
            ("secret_id", "bad/value", CredentialError::InvalidSecret),
            (
                "endpoint",
                "wss://asr.cloud.tencent.com/asr/v2?x=1",
                CredentialError::InvalidEndpoint,
            ),
            (
                "endpoint",
                "https://asr.cloud.tencent.com/asr/v2",
                CredentialError::InvalidEndpoint,
            ),
            ("model", "bad model", CredentialError::InvalidModel),
            (
                "token",
                "FAKESECRET_synthetic",
                CredentialError::InvalidToken,
            ),
            ("token", "***", CredentialError::InvalidToken),
            (
                "token",
                "synthetic secret key",
                CredentialError::InvalidToken,
            ),
        ] {
            let mut entry = tencent_voice_entry();
            entry[key] = Value::String(value.into());
            assert_eq!(
                validate_tencent_entry(entry.as_object().unwrap()),
                Err(expected),
                "{key}: {value}"
            );
        }
        // 末尾斜杠与默认值仍是 Python 读盘接受的形式。
        let mut entry = tencent_voice_entry();
        entry["endpoint"] = Value::String(DEFAULT_ENDPOINT.into());
        entry["model"] = Value::String(String::new());
        assert_eq!(validate_tencent_entry(entry.as_object().unwrap()), Ok(()));
        // 边缘是 Unicode 空白（Python 运行期也会裁掉）时，校验与运行期一致地接受。
        let mut entry = tencent_voice_entry();
        entry["app_id"] = Value::String("\u{85}1259220000\u{a0}".into());
        entry["secret_id"] = Value::String("\u{3000}AKIDsyntheticSecretId\u{3000}".into());
        entry["token"] = Value::String("\u{85}syntheticSecretKey\u{a0}".into());
        entry["model"] = Value::String("\u{3000}Hy-ASR-3.0-preview\u{85}".into());
        entry["endpoint"] = Value::String(format!("\u{85}{DEFAULT_ENDPOINT}\u{3000}"));
        assert_eq!(validate_tencent_entry(entry.as_object().unwrap()), Ok(()));
    }

    #[test]
    fn voice_save_writes_tencent_credentials_without_touching_tmt() {
        let temp = directory();
        let root = temp.path();
        let tmt_path = root.join(TENCENT_FILE);
        write_private(
            &tmt_path,
            Some(&serde_json::json!({"secret_id": "id", "secret_key": "key"})),
        )
        .unwrap();
        let before = read(&tmt_path);
        // 只有 SecretKey 时还不能建条目：AppID 和 SecretID 也是签名必需的。
        assert_eq!(
            save_voice_in(
                root,
                &voice(VoiceKind::Asr, "tencent", "", Some("syntheticSecretKey"))
            ),
            Err(CredentialError::TokenRequired)
        );
        assert!(!root.join(VOICE_FILE).exists());
        let mut created = voice(
            VoiceKind::Asr,
            "tencent",
            "Hy-ASR-3.0-preview",
            Some("syntheticSecretKey"),
        );
        created.app_id = Some("1259220000");
        created.secret_id = Some("AKIDsyntheticSecretId");
        created.endpoint = DEFAULT_ENDPOINT;
        save_voice_in(root, &created).unwrap();
        let document = read(&root.join(VOICE_FILE));
        assert_eq!(document["asr"]["provider"], "tencent");
        assert_eq!(document["asr"]["app_id"], "1259220000");
        assert_eq!(document["asr"]["secret_id"], "AKIDsyntheticSecretId");
        assert_eq!(document["asr"]["token"], "syntheticSecretKey");
        assert_eq!(document["asr"]["model"], "Hy-ASR-3.0-preview");
        assert_eq!(read(&tmt_path), before);
        assert!(status_in(root).unwrap().tencent.is_some());
        // 空白的后一次保存保留三项凭据，只改模型。
        let mut kept = voice(VoiceKind::Asr, "tencent", "16k_zh", None);
        kept.app_id = Some("  ");
        kept.secret_id = Some("");
        save_voice_in(root, &kept).unwrap();
        let document = read(&root.join(VOICE_FILE));
        assert_eq!(document["asr"]["app_id"], "1259220000");
        assert_eq!(document["asr"]["secret_id"], "AKIDsyntheticSecretId");
        assert_eq!(document["asr"]["token"], "syntheticSecretKey");
        assert_eq!(document["asr"]["model"], "16k_zh");
    }

    #[test]
    fn voice_clear_removes_a_tencent_entry_and_keeps_the_others() {
        let temp = directory();
        let root = temp.path();
        let path = root.join(VOICE_FILE);
        let main = tencent_voice_entry();
        write_private(
            &path,
            Some(&serde_json::json!({
                "asr": main,
                "asr_profiles": {"openai": {"token": "sk-o"}}
            })),
        )
        .unwrap();
        clear_voice_in(root, VoiceKind::Asr, "tencent").unwrap();
        let document = read(&path);
        assert_eq!(document["asr"]["provider"], "openai");
        assert_eq!(document["asr"]["token"], "sk-o");
        assert!(document.get("asr_profiles").is_none());
        assert!(!status_in(root).unwrap().voice_invalid);

        // 分槽里的腾讯条目可以单独清掉，默认识别槽不动。
        let profile = tencent_voice_entry();
        write_private(
            &path,
            Some(&serde_json::json!({
                "asr": {"provider": "openai", "token": "sk-o"},
                "asr_profiles": {"tencent": profile}
            })),
        )
        .unwrap();
        clear_voice_in(root, VoiceKind::Asr, "tencent").unwrap();
        let document = read(&path);
        assert_eq!(document["asr"]["provider"], "openai");
        assert!(document.get("asr_profiles").is_none());
    }

    #[test]
    fn follows_the_voice_providers_doubao_and_endpoint_rules() {
        let temp = directory();
        let root = temp.path();
        let mut doubao = voice(VoiceKind::Asr, "doubao", "", Some("api-key"));
        doubao.auth_mode = "legacy";
        assert_eq!(
            save_voice_in(root, &doubao),
            Err(CredentialError::TokenRequired)
        );
        doubao.app_key = Some("<app key>");
        assert_eq!(
            save_voice_in(root, &doubao),
            Err(CredentialError::InvalidSecret)
        );
        doubao.app_key = Some("app-1");
        doubao.endpoint = "https://openspeech.bytedance.com/api/v3/sauc/bigmodel";
        assert_eq!(
            save_voice_in(root, &doubao),
            Err(CredentialError::InvalidEndpoint)
        );
        doubao.endpoint = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel";
        doubao.resource_id = "volc.bigasr.sauc.duration";
        save_voice_in(root, &doubao).unwrap();
        let document = read(&root.join(VOICE_FILE));
        assert_eq!(document["asr"]["app_key"], "app-1");
        assert_eq!(document["asr"]["doubao_auth_mode"], "legacy");
        let status = status_in(root).unwrap();
        assert_eq!(
            status.voice_asr[0].resource_id.as_deref(),
            Some("volc.bigasr.sauc.duration")
        );
        assert_eq!(status.voice_asr[0].auth_mode.as_deref(), Some("legacy"));
        let mut stored = document.clone();
        stored["asr"]["doubao_auth_mode"] = Value::String(String::new());
        write_private(&root.join(VOICE_FILE), Some(&stored)).unwrap();
        assert_eq!(
            status_in(root).unwrap().voice_asr[0].auth_mode.as_deref(),
            Some("api_key")
        );

        // Switching to the single API key drops the stored App Key.
        let mut api_key = voice(VoiceKind::Asr, "doubao", "", None);
        api_key.auth_mode = "api_key";
        save_voice_in(root, &api_key).unwrap();
        let document = read(&root.join(VOICE_FILE));
        assert!(document["asr"].get("app_key").is_none());
        assert!(document["asr"].get("resource_id").is_none());
        assert_eq!(
            status_in(root).unwrap().voice_asr[0].resource_id.as_deref(),
            Some(DOUBAO_DEFAULT_RESOURCE)
        );

        assert_eq!(
            save_voice_in(root, &voice(VoiceKind::Asr, "whisper", "", Some("sk"))),
            Err(CredentialError::InvalidProvider)
        );
        assert_eq!(
            save_voice_in(root, &voice(VoiceKind::Polish, "mistral", "", Some("sk"))),
            Err(CredentialError::InvalidProvider)
        );
        let mut http = voice(VoiceKind::Polish, "openai", "", Some("sk"));
        http.endpoint = "http://api.openai.com/v1/chat/completions";
        assert_eq!(
            save_voice_in(root, &http),
            Err(CredentialError::InvalidEndpoint)
        );
    }

    #[test]
    fn caps_the_profile_count_at_the_providers_limit() {
        let temp = directory();
        let root = temp.path();
        for index in 0..MAX_AI_PROFILES {
            save_ai_in(
                root,
                &format!("p{index}"),
                "https://a.example/v1",
                "m",
                Some("sk"),
            )
            .unwrap();
        }
        assert_eq!(
            save_ai_in(root, "one-more", "https://a.example/v1", "m", Some("sk")),
            Err(CredentialError::TooManyProfiles)
        );
        assert_eq!(status_in(root).unwrap().ai.len(), MAX_AI_PROFILES);
    }

    #[test]
    fn oversized_private_document_is_rejected_after_a_bounded_read() {
        let temp = directory();
        let path = temp.path().join(AI_FILE);
        std::fs::write(&path, vec![b' '; MAX_PROVIDER_CONFIG_BYTES + 1]).unwrap();
        assert!(matches!(
            read_private(&path),
            Err(CredentialError::Existing)
        ));
    }

    #[cfg(unix)]
    #[test]
    fn publishes_into_the_open_directory_after_its_path_is_replaced() {
        use std::ffi::OsStr;
        use std::os::unix::fs::symlink;

        let temp = directory();
        let root = temp.path();
        let original = root.join("original");
        let outside = root.join("outside");
        std::fs::create_dir(&original).unwrap();
        std::fs::create_dir(&outside).unwrap();
        let directory = rustix::fs::open(
            &original,
            rustix::fs::OFlags::RDONLY
                | rustix::fs::OFlags::DIRECTORY
                | rustix::fs::OFlags::CLOEXEC
                | rustix::fs::OFlags::NONBLOCK,
            rustix::fs::Mode::empty(),
        )
        .unwrap();
        let moved = root.join("moved");
        std::fs::rename(&original, &moved).unwrap();
        symlink(&outside, &original).unwrap();

        let value = b"{\"token\":\"synthetic-token\"}\n";
        write_private_at(&directory, OsStr::new(AI_FILE), value).unwrap();

        assert!(moved.join(AI_FILE).is_file());
        assert!(!outside.join(AI_FILE).exists());
    }
}
