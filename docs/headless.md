# Standalone MCP server

Build on Linux with Rust, a C compiler, pkg-config and FFmpeg development libraries (avcodec, avformat, avutil and swscale). No Qt, display or desktop viewer is required.

```sh
cargo build --release --locked -p qvrplay-mcp
cd target/release
./qvrplay-mcp --force-login --remember-password --save-only
./qvrplay-mcp --list
```

The first command in the release directory prompts for the recorder address, login, optional session name and a hidden password. Add `--insecure` for a self-signed certificate only on a trusted network. This disables identity verification for that session. Omit `--remember-password` to save only the session details.

## Connect a client

Configure your MCP client to launch the executable with a saved name or `host[:port]/login`. For example, to share two recorders over stdio use

```json
{
  "mcpServers": {
    "cameras": {
      "command": "/opt/qvrplay/qvrplay-mcp",
      "args": ["--qvr", "Office", "--qvr", "home.example/viewer"]
    }
  }
}
```

For remote use, run the command over SSH with `ssh -T user@server /opt/qvrplay/qvrplay-mcp Office`. The process listens on standard input and writes protocol messages to standard output. It opens no listening port. Use a restricted QVR account. Your client may send camera images and metadata to its AI provider.

Only recorders selected at startup are exposed. Call `list_sessions` for their labels. With multiple recorders, pass `session` on every other tool call. Use `list_cameras`, `camera_health`, `list_events`, `recordings`, `snapshot` and `watch_camera` for read-only access. When a request detects a lost session the server attempts to reconnect that recorder and retry once. After a failed reconnect it waits at least ten seconds before another attempt on demand. For interactive viewer control use the [desktop adapter](guide.md#local-mcp-access).

Use the short `alias` from `list_cameras`, such as `{"session":"Office","camera":"cam2"}`. Each recorder has its own aliases. They follow camera IDs across discovery reordering during reconnect. Fetch the list again after restarting the server. Full recorder IDs and exact unique names also work. Duplicate names return matching aliases. A truncated ID can suggest an alias but cannot select a camera.

## Session and password options

With a terminal and no selector, choose a saved session by number. An unknown selector fails. Missing passwords are prompted for only at a terminal. Unattended starts need an explicit selector and a saved password or password option. Use `--force-login` to create or replace a login. Supply options for each recorder after its selector.

```sh
./qvrplay-mcp --force-login office.example/viewer --name Office \
  --password-file /run/secrets/qvr --remember-password --save-only
./qvrplay-mcp --temporary --force-login office.example/viewer \
  --password-file /run/secrets/qvr
```

`--temporary` leaves saved settings and passwords untouched. `--save-only` exits after provisioning. Use a private regular password file (mode 0600). The less private `--password VALUE` and `--password=VALUE` forms overwrite the password argument in the running process on glibc Linux. The original value can still appear during launch, in shell history or in audit logs.

Desktop and standalone share `recorders.json` in `$XDG_STATE_HOME/qvrplay` (default `~/.local/state/qvrplay`) for the same OS user. Passwords are separate and bound to the HTTPS origin, username and certificate policy. On Linux, install `secret-tool` and unlock Secret Service, or set `QVRPLAY_KEY_FILE` before saving passwords on a headless server. For example, generate a new key once outside the state directory

```sh
export QVRPLAY_KEY_FILE="$HOME/.qvrplay-key"
(umask 077; set -C; head -c 32 /dev/urandom > "$QVRPLAY_KEY_FILE")
```

Provide the same environment variable to the server at every launch. The key must contain exactly 32 random bytes with owner-only permissions. It encrypts passwords with AES-256-GCM in the state directory. Keep it private and back it up separately. Losing it requires entering the passwords again.
