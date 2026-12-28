use anyhow::{Context, Result, bail, ensure};
use qvrplay_client::sessions::{self, Recorder};
use std::{
    fs,
    io::{self, IsTerminal, Read, Write},
    path::{Path, PathBuf},
};
use zeroize::Zeroizing;

const HELP: &str = r#"qvrplay-mcp [OPTIONS] [--qvr] HOST[:PORT]/LOGIN|NAME [OPTIONS] ...
Serve one or more QVR Pro recorders over MCP stdio (default) or a local socket. Repeat --qvr to add a recorder.
With no selector, choose a saved session at the terminal.

  --listen               Keep logins open on the local qvrplay-mcp socket
  --mcp                  Bridge stdio to an existing --listen process (use alone)
  --force-login          Authenticate afresh and create or update sessions
  --temporary            Never change saved sessions or passwords
  --save-only            Provision sessions and exit instead of serving MCP
  --list                 Print saved sessions and exit
  --help                 Show this help

Per recorder (place after the corresponding selector):
  --name NAME            Session label, also usable as the selector
  --insecure             Accept untrusted HTTPS certificates for a new login
  --password-file PATH   Read a password from a private file (recommended)
  --password VALUE       Pass a password in argv (may leak via history/auditing)
  --remember-password    Save a password after login, using the credential store

Run qvrplay-mcp --listen Office once, then configure the agent to start
qvrplay-mcp --mcp or qvrplay --mcp under the same account. The socket is
$XDG_RUNTIME_DIR/qvrplay-mcp and is shared with desktop Local MCP access.

Use --force-login with HOST/LOGIN, or supply --host HOST --login LOGIN.
For unattended use supply a password source or an existing stored credential.
"#;

#[derive(Default)]
pub struct Options {
    pub listen: bool,
    pub bridge: bool,
    pub temporary: bool,
    pub force: bool,
    pub save_only: bool,
    pub list: bool,
    pub endpoints: Vec<Input>,
}
#[derive(Default)]
pub struct Input {
    selector: Option<String>,
    host: Option<String>,
    login: Option<String>,
    name: Option<String>,
    password: Option<Zeroizing<String>>,
    password_file: Option<PathBuf>,
    insecure: bool,
    remember: bool,
}

pub fn parse() -> Result<Options> {
    // Rust has copied the argument strings. Erase the original Linux argv before
    // opening files, connecting to a recorder or waiting at any prompt.
    let mut args = std::env::args_os().skip(1).collect::<Vec<_>>();
    unsafe extern "C" {
        fn scrub_password_args();
    }
    unsafe { scrub_password_args() };
    let mut opts = Options::default();
    if args.len() == 1 && args[0] == "--mcp" {
        opts.bridge = true;
        return Ok(opts);
    }
    let mut input = Input::default();
    let mut iter = args.drain(..);
    while let Some(raw) = iter.next() {
        let mut flag = raw
            .into_string()
            .map_err(|_| anyhow::anyhow!("Expected UTF-8 argument"))?;
        let mut value = || {
            iter.next()
                .and_then(|v| v.into_string().ok())
                .context("Option requires a UTF-8 value")
        };
        match flag.as_str() {
            "-h" | "--help" => {
                println!("{HELP}");
                std::process::exit(0)
            }
            "--listen" => opts.listen = true,
            "--temporary" => opts.temporary = true,
            "--force-login" => opts.force = true,
            "--save-only" => opts.save_only = true,
            "--list" => opts.list = true,
            "--insecure" => input.insecure = true,
            "--remember-password" => input.remember = true,
            "--name" => input.name = Some(value()?),
            "--host" => input.host = Some(value()?),
            "--login" | "--user" => input.login = Some(value()?),
            "--password-file" => input.password_file = Some(value()?.into()),
            "--password" => input.password = Some(Zeroizing::new(value()?)),
            _ if flag.starts_with("--password=") => {
                flag.drain(.."--password=".len());
                input.password = Some(Zeroizing::new(flag));
            }
            _ if flag == "--qvr" || !flag.starts_with('-') => {
                if input.selector.is_some() {
                    opts.endpoints.push(std::mem::take(&mut input))
                }
                input.selector = Some(if flag == "--qvr" { value()? } else { flag });
            }
            _ => bail!("Unknown option. See --help."),
        }
    }
    opts.endpoints.push(input);
    ensure!(
        !opts.listen || !(opts.list || opts.save_only),
        "--listen conflicts with --list and --save-only"
    );
    ensure!(
        !opts.save_only || !opts.temporary,
        "--save-only conflicts with --temporary"
    );
    Ok(opts)
}

struct Echo(libc::termios);
impl Drop for Echo {
    fn drop(&mut self) {
        unsafe {
            libc::tcsetattr(0, libc::TCSANOW, &self.0);
        }
        eprintln!();
    }
}

fn prompt(label: &str, secret: bool) -> Result<String> {
    ensure!(
        io::stdin().is_terminal(),
        "Terminal required for missing login information"
    );
    eprint!("{label} ");
    io::stderr().flush()?;
    let _guard = if secret {
        // Fail closed on terminals that cannot disable echo.
        unsafe {
            let mut term = std::mem::zeroed();
            ensure!(libc::tcgetattr(0, &mut term) == 0, "No terminal settings");
            let saved = term;
            term.c_lflag &= !libc::ECHO;
            ensure!(
                libc::tcsetattr(0, libc::TCSANOW, &term) == 0,
                "Cannot disable password echo"
            );
            Some(Echo(saved))
        }
    } else {
        None
    };
    let mut line = String::new();
    ensure!(io::stdin().read_line(&mut line)? > 0, "Input closed");
    line.truncate(line.trim_end_matches(['\n', '\r']).len());
    Ok(line)
}
pub fn list(rows: &[Recorder]) {
    for (i, r) in rows.iter().enumerate() {
        eprintln!(
            "  {}. {}  {}/{}{}{}",
            i + 1,
            r.name,
            r.host,
            r.user,
            if r.remembered {
                "  [password saved]"
            } else {
                ""
            },
            if r.allow { "  [unverified TLS]" } else { "" }
        );
    }
}
pub struct Login {
    pub row: Recorder,
    pub password: Zeroizing<String>,
    save: bool,
    remember: bool,
}
impl Login {
    pub fn persist(&self, dir: &Path) -> Result<()> {
        if self.save {
            sessions::save(
                dir,
                self.row.clone(),
                self.remember.then_some(self.password.as_str()),
            )?;
        }
        Ok(())
    }
}

fn password_file(path: PathBuf) -> Result<Zeroizing<String>> {
    use std::os::unix::fs::PermissionsExt;
    let file = fs::File::open(path).context("Cannot open password file")?;
    let info = file.metadata()?;
    ensure!(
        info.is_file() && info.permissions().mode() & 0o077 == 0,
        "Password file must be a private regular file (chmod 600)"
    );
    let mut pw = Zeroizing::new(String::new());
    file.take(4097).read_to_string(&mut pw)?;
    ensure!(pw.len() <= 4096, "Password file too long");
    let len = pw.trim_end_matches(['\n', '\r']).len();
    pw.truncate(len);
    Ok(pw)
}

pub fn resolve(mut input: Input, rows: &[Recorder], force: bool, temporary: bool) -> Result<Login> {
    let tty = io::stdin().is_terminal();
    ensure!(
        input.password.is_none() || input.password_file.is_none(),
        "Choose only one password source"
    );
    ensure!(
        input.selector.is_none() || (input.host.is_none() && input.login.is_none()),
        "Specify either a selector or --host and --login"
    );
    let mut row = if force {
        let mut row = if let Some(spec) = input.selector.as_deref() {
            let (host, user) = spec
                .split_once('/')
                .context("--force-login requires HOST/LOGIN")?;
            Recorder::new(host, user)?
        } else {
            ensure!(
                tty || (input.host.is_some() && input.login.is_some()),
                "Provide HOST/LOGIN with --force-login"
            );
            let host = match input.host {
                Some(h) => h,
                None => prompt("Recorder host[:port]:", false)?,
            };
            let user = match input.login {
                Some(u) => u,
                None => prompt("Login:", false)?,
            };
            Recorder::new(host.trim(), user.trim())?
        };
        row.allow = input.insecure;
        if tty && input.name.is_none() {
            input.name = Some(prompt("Session name (optional):", false)?);
        }
        row
    } else {
        ensure!(
            input.host.is_none() && input.login.is_none() && !input.insecure,
            "Use --force-login for new credentials or TLS policy"
        );
        let saved = if let Some(spec) = input.selector.as_deref() {
            rows.iter()
                .find(|r| match spec.split_once('/') {
                    Some((host, user)) => r.matches(host, user),
                    None => !spec.is_empty() && r.name.eq_ignore_ascii_case(spec),
                })
                .context("Unknown session. Use --force-login HOST/LOGIN to create it.")?
        } else {
            ensure!(
                tty,
                "No recorder selected. Specify --qvr HOST/LOGIN or --qvr NAME."
            );
            ensure!(!rows.is_empty(), "No saved sessions. Use --force-login.");
            list(rows);
            let number: usize = prompt("Select session number:", false)?
                .trim()
                .parse()
                .context("Expected session number")?;
            rows.get(number.wrapping_sub(1))
                .context("Invalid session number")?
        };
        saved.clone()
    };
    let rename = input.name.is_some();
    if let Some(name) = input.name {
        row.name = name.trim().into();
    }
    if !temporary {
        sessions::check_name(rows, &row)?;
    }
    let supplied = input.password.is_some() || input.password_file.is_some();
    let password = if let Some(pw) = input.password {
        pw
    } else if let Some(path) = input.password_file {
        password_file(path)?
    } else if !force && row.remembered {
        match row.password() {
            Ok(pw) => pw,
            Err(_) if tty => Zeroizing::new(prompt("Saved password unavailable. Password:", true)?),
            Err(_) => bail!("Cannot unlock stored password. Supply --password-file or --password."),
        }
    } else if tty {
        Zeroizing::new(prompt(&format!("Password for {}:", row.label()), true)?)
    } else {
        bail!("Password required. Supply --password-file or --password.")
    };
    ensure!(!password.is_empty(), "Password cannot be empty");
    let remember = input.remember || (!force && row.remembered && !supplied);
    ensure!(
        !rename || force || !supplied || input.remember || !row.remembered || temporary,
        "To replace a saved password while renaming, use --remember-password"
    );
    Ok(Login {
        row,
        password,
        save: !temporary && (force || input.remember || rename),
        remember,
    })
}
