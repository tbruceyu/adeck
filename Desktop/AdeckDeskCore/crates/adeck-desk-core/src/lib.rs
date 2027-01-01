//! Cross-platform Rust core library for Adeck Desktop (`Desktop/AdeckDeskCore`).
//!
//! Owns platform-neutral desktop subsystems intended to be shared across macOS,
//! Linux, and future Windows desktop frontends:
//! - Token-authenticated reverse-SSH RPC channel (`ssh_channel`, `protocol`, `helper_script`)
//! - Kernel peer identity verification (`peer_verify`: macOS `LOCAL_PEERPID`, Linux `SO_PEERCRED`)
//! - OpenSSH config parser, invocation identity, remote prompt & clone builder (`ssh_config`, `ssh_identity`)
//! - Remote workspace path/listing/session parsers and SHA-256 cache layout (`remote_workspace`)
//! - Unified `AdeckDaemon` path resolution, loopback TCP + UDS HTTP/1.1 + SSE client (`daemon_paths`, `daemon_client`)

pub mod daemon_client;
pub mod daemon_paths;
pub mod helper_script;
pub mod peer_verify;
pub mod protocol;
pub mod remote_workspace;
pub mod ssh_channel;
pub mod ssh_config;
pub mod ssh_identity;

pub use daemon_client::{
    AdeckDaemonClient, DaemonClientError, DaemonHttpResponse, DaemonSseEvent,
    IncrementalChunkedDecoder, ParsedHttpHeaders, SseStreamDecoder, build_http_request,
    decode_chunked_body, parse_http_headers,
};
pub use daemon_paths::{AdeckDaemonEndpoint, AdeckDaemonPaths, is_pid_alive, resolve_daemon_paths};
pub use helper_script::REMOTE_SSH_HELPER_PY;
pub use peer_verify::{
    PeerCredentials, ancestor_pid_chain, current_uid, executable_path, has_ancestor,
    is_ssh_client_executable, parent_pid,
};
pub use protocol::{
    CLIPBOARD_AUTO_COMPRESS_THRESHOLD_BYTES, ChannelError, HelloInfo, ListDirResult,
    MAX_BATCH_IMAGE_BYTES, MAX_HEADER_BYTES, MAX_PAYLOAD_BYTES, MAX_RETAINED_REMOTE_IMAGES,
    MAX_SINGLE_IMAGE_BYTES, PROTOCOL_VERSION, REMOTE_IMAGE_TTL_SECS, RemoteDirEntry,
    RemoteFileStat, RemoteGitOperation, RemoteGitResult, SUPPORTED_IMAGE_EXTENSIONS,
    UPLOAD_CHUNK_BYTES, UploadImageResult, WriteFileResult, detect_image_extension, encode_frame,
    format_path_for_terminal_paste, generate_session_token_hex, is_supported_image_extension,
    make_safe_remote_image_filename, random_hex, shell_quote_posix,
};
pub use remote_workspace::{
    RemoteAgentSessionEntry, SUPPORTED_REMOTE_AGENT_CLIS, normalize_remote_path,
    parse_agent_session_list, parse_directory_listing, parse_installed_agent_clis,
    remote_cache_relative_path, sha256, sha256_prefix8_hex,
};
#[cfg(unix)]
pub use ssh_channel::{
    ChannelStateCallback, PeerSurfaceResolver, RemoteSshChannel, RemoteSshChannelBroker,
};
pub use ssh_config::{SshConfigHostEntry, load_default as load_default_ssh_config, parse_contents as parse_ssh_config_contents, parse_file as parse_ssh_config_file};
pub use ssh_identity::{
    ParsedSshInvocation, ParsedSshWrapperInvocation, SshConnectionIdentity,
    apply_remote_directory, environment_prefix_tokens, is_generated_remote_cd_command,
    parse_remote_prompt_directory, parse_ssh_invocation, parse_wrapper_invocation,
    remote_cd_command, stripping_ghostty_forwarded_env_options, wrapper_flags,
};
