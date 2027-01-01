// SPDX-License-Identifier: MIT
//! Backup for the switch's independent volume event readers. Standalone launchers
//! can also wait for readiness and return.request; the shell owns Android restore.
use std::fs;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const UP: usize = 115;
const DOWN: usize = 114;
const SESSION: &str = "/data/local/tmp/oneios/control/keys/session";
const SAMPLE_INTERVAL: Duration = Duration::from_millis(500);
const FEED_INTERVAL: Duration = Duration::from_secs(2);

struct Args<'a> {
    token: &'a str,
    paths: &'a [String],
    directory: Option<&'a Path>,
    feed_watchdogs: bool,
}

impl<'a> Args<'a> {
    fn parse(mut args: &'a [String]) -> Option<Self> {
        let (mut directory, mut feed_watchdogs) = (None, false);
        loop {
            match args.first().map(String::as_str) {
                Some("--session-dir") if directory.is_none() => {
                    let path = Path::new(args.get(1)?);
                    if !path.is_absolute() {
                        return None;
                    }
                    directory = Some(path);
                    args = &args[2..];
                }
                Some("--feed-watchdogs") if !feed_watchdogs => {
                    feed_watchdogs = true;
                    args = &args[1..];
                }
                _ => break,
            }
        }
        let (token, paths) = args.split_first()?;
        if token.is_empty()
            || token.starts_with("--")
            || token.trim() != token
            || paths.is_empty()
            || (feed_watchdogs && directory.is_none())
            || !paths.iter().all(|path| {
                path.strip_prefix("/dev/input/event")
                    .is_some_and(|n| !n.is_empty() && n.bytes().all(|c| c.is_ascii_digit()))
            })
        {
            return None;
        }
        Some(Self { token, paths, directory, feed_watchdogs })
    }

    fn token_path(&self) -> PathBuf {
        self.directory.map_or_else(|| PathBuf::from(SESSION), |dir| dir.join("volume.token"))
    }
}

struct RequestWatch {
    fd: OwnedFd,
    request: PathBuf,
}

impl RequestWatch {
    fn new(directory: &Path) -> io::Result<Self> {
        let path = std::ffi::CString::new(directory.as_os_str().as_bytes())?;
        // SAFETY: flags only; the new descriptor is owned below.
        let fd = unsafe { libc::inotify_init1(libc::IN_CLOEXEC | libc::IN_NONBLOCK) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: inotify_init1 returned a fresh descriptor.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        let mask = libc::IN_CREATE
            | libc::IN_MOVED_TO
            | libc::IN_DELETE
            | libc::IN_MOVED_FROM
            | libc::IN_DELETE_SELF
            | libc::IN_MOVE_SELF
            | libc::IN_ONLYDIR;
        // SAFETY: the directory path is NUL-terminated and valid for the call.
        if unsafe { libc::inotify_add_watch(fd.as_raw_fd(), path.as_ptr(), mask) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self { fd, request: directory.join("return.request") })
    }
}

fn wait(watch: Option<&RequestWatch>, delay: Duration) -> io::Result<()> {
    let mut fd = libc::pollfd { fd: watch.map_or(-1, |w| w.fd.as_raw_fd()), events: libc::POLLIN, revents: 0 };
    let timeout = delay.as_nanos().div_ceil(1_000_000).min(i32::MAX as u128) as i32;
    // SAFETY: one valid pollfd; -1 deliberately disables the optional watch.
    if unsafe { libc::poll(&mut fd, 1, timeout) } < 0 {
        return Err(io::Error::last_os_error());
    }
    if fd.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
        return Err(io::Error::other("return-request watch failed"));
    }
    if fd.revents & libc::POLLIN != 0 {
        let mut events = [0u8; 4096];
        // SAFETY: the descriptor is readable; events is a writable buffer of the given size.
        if unsafe { libc::read(fd.fd, events.as_mut_ptr().cast(), events.len()) } <= 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

fn watchdog_nodes(root: &Path) -> Vec<PathBuf> {
    let mut nodes = vec![root.join("dev/watchdog"), root.join("dev/softdog")];
    if let Ok(entries) = fs::read_dir(root.join("sys/class/watchdog")) {
        for entry in entries.flatten() {
            let path = entry.path();
            if fs::read_to_string(path.join("state")).is_ok_and(|s| s.trim() == "active")
                && fs::read_to_string(path.join("identity")).is_ok_and(|s| s.to_ascii_lowercase().contains("soft"))
            {
                nodes.push(root.join("dev").join(entry.file_name()));
            }
        }
    }
    nodes.sort();
    nodes.dedup();
    nodes
}

fn feed_watchdogs(nodes: &[PathBuf]) {
    for node in nodes {
        if fs::symlink_metadata(node).is_ok_and(|m| m.file_type().is_char_device()) {
            if let Ok(mut file) =
                fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW).open(node)
            {
                let _ = file.write_all(b"V");
            }
        }
    }
}

fn volume_bits(bits: &[u8; 16]) -> u8 {
    let set = |key: usize| u8::from(bits[key / 8] & (1 << (key % 8)) != 0);
    set(UP) | (set(DOWN) << 1)
}

fn sample(paths: &[String]) -> Option<bool> {
    let (mut supported, mut pressed) = (0, 0);
    for path in paths {
        // Reopen on each sample so a replaced evdev node cannot leave stale state.
        let file =
            fs::OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW).open(path).ok()?;
        let read = |number: u32| {
            let mut bits = [0u8; 16];
            // Linux _IOC(_IOC_READ, 'E', number, 16). Only the first 128 key bits
            // are needed. SAFETY: the kernel can write at most 16 bytes to bits.
            let rc = unsafe { libc::ioctl(file.as_raw_fd(), (0x8010_4500u32 | number) as _, bits.as_mut_ptr()) };
            (rc >= 15).then(|| volume_bits(&bits))
        };
        let keys = read(0x21)?; // EVIOCGBIT(EV_KEY)
        supported |= keys;
        pressed |= keys & read(0x18)?; // EVIOCGKEY
    }
    (supported == 3).then_some(pressed == 3)
}

#[derive(Default)]
struct Hold {
    samples: u8,
    missed: bool,
}

impl Hold {
    fn update(&mut self, both: bool) -> bool {
        if both {
            self.samples += 1;
        } else if self.missed {
            self.samples = 0;
        }
        self.missed = !both;
        self.samples >= 7
    }
}

fn parent_pid() -> libc::pid_t {
    // SAFETY: getppid takes no arguments.
    unsafe { libc::getppid() }
}

fn run(
    args: &Args<'_>,
    mut sample: impl FnMut(&[String]) -> Option<bool>,
    mut ready: impl FnMut() -> io::Result<()>,
) -> i32 {
    let watch = match args.directory.map(RequestWatch::new).transpose() {
        Ok(watch) => watch,
        Err(_) => return 2,
    };
    let token_path = args.token_path();
    let watchdogs = if args.feed_watchdogs { watchdog_nodes(Path::new("/")) } else { Vec::new() };
    let parent = parent_pid();
    let mut hold = Hold::default();
    let (mut next_sample, mut next_feed) = (Instant::now(), Instant::now());
    let mut armed = false;
    loop {
        if parent == 1 || parent_pid() != parent {
            return 2;
        }
        match fs::read_to_string(&token_path) {
            Ok(s) if s.trim_end() == args.token => (),
            _ => return 2,
        }
        if let Some(watch) = &watch {
            match watch.request.try_exists() {
                Ok(true) => return 43,
                Ok(false) => (),
                Err(_) => return 2,
            }
        }
        let now = Instant::now();
        // Directory events must not count as extra key samples or shorten a hold.
        if now >= next_sample {
            let Some(both) = sample(args.paths) else { return 2 };
            if hold.update(both) {
                return 42;
            }
            next_sample = now + SAMPLE_INTERVAL;
            if !armed {
                if args.directory.is_some() && ready().is_err() {
                    return 2;
                }
                armed = true;
            }
        }
        if args.feed_watchdogs && now >= next_feed {
            feed_watchdogs(&watchdogs);
            next_feed = now + FEED_INTERVAL;
        }
        if wait(watch.as_ref(), next_sample.saturating_duration_since(Instant::now())).is_err() {
            return 2;
        }
    }
}

pub(crate) fn main(args: &[String]) -> i32 {
    let Some(args) = Args::parse(args) else { return 2 };
    run(&args, sample, || io::stdout().lock().write_all(b"ready\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct Directory(PathBuf);

    impl Directory {
        fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "oneios-volume-hold-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&path).unwrap();
            fs::write(path.join("volume.token"), "test\n").unwrap();
            Self(path)
        }

        fn args(&self) -> Vec<String> {
            vec!["--session-dir".into(), self.0.display().to_string(), "test".into(), "/dev/input/event0".into()]
        }
    }

    impl Drop for Directory {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    fn split_keys_and_unrelated_buttons() {
        let mut bits = [0; 16];
        bits[14] = 1 << 4; // power
        assert_eq!(volume_bits(&bits), 0);
        bits[14] |= 1 << 2;
        assert_eq!(volume_bits(&bits), 2);
        bits[14] |= 1 << 3;
        assert_eq!(volume_bits(&bits), 3);
        assert_eq!(main(&["token".into(), "/dev/input/event0/../event2".into()]), 2);
    }

    #[test]
    fn three_seconds_with_one_miss_but_never_two() {
        let mut h = Hold::default();
        for down in [true, true, true, true, true, true, false, false, true, true, false, true, true, true, true] {
            assert!(!h.update(down));
        }
        assert!(h.update(true));
    }

    #[test]
    fn standalone_options_preserve_legacy_and_require_absolute_session_directory() {
        let legacy = ["test".into(), "/dev/input/event0".into(), "/dev/input/event3".into()];
        let args = Args::parse(&legacy).unwrap();
        assert_eq!(args.token_path(), Path::new(SESSION));
        assert!(!args.feed_watchdogs);
        for args in [
            vec!["--session-dir", "relative", "test", "/dev/input/event0"],
            vec!["--feed-watchdogs", "test", "/dev/input/event0"],
            vec!["--session-dir", "/tmp/test", "--session-dir", "/tmp/other", "test", "/dev/input/event0"],
            vec!["--session-dir", "/tmp/test", "test", "/dev/input/event0/../event2"],
        ] {
            assert!(Args::parse(&args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>()).is_none());
        }
        let args = ["--feed-watchdogs", "--session-dir", "/tmp/test", "test", "/dev/input/event0"].map(str::to_owned);
        let args = Args::parse(&args).unwrap();
        assert!(args.feed_watchdogs);
        assert_eq!(args.token_path(), Path::new("/tmp/test/volume.token"));
    }

    #[test]
    fn failed_sample_and_stale_token_never_report_readiness() {
        let dir = Directory::new();
        let argv = dir.args();
        let args = Args::parse(&argv).unwrap();
        assert_eq!(run(&args, |_| None, || panic!("failed key ioctl reported ready")), 2);
        fs::write(dir.0.join("volume.token"), "another session").unwrap();
        assert_eq!(run(&args, |_| panic!("stale session sampled keys"), || panic!("stale session ready")), 2);
    }

    #[test]
    fn request_before_start_refuses_readiness_and_request_after_ready_wakes_without_another_sample() {
        let dir = Directory::new();
        let argv = dir.args();
        let args = Args::parse(&argv).unwrap();
        let request = dir.0.join("return.request");
        let mut samples = 0;
        let mut readies = 0;
        assert_eq!(
            run(
                &args,
                |_| {
                    samples += 1;
                    assert_eq!(samples, 1, "a filesystem event must not add a key sample");
                    Some(false)
                },
                || {
                    readies += 1;
                    fs::write(&request, "test return")
                }
            ),
            43
        );
        assert_eq!((samples, readies), (1, 1));
        assert_eq!(run(&args, |_| panic!("pending return sampled keys"), || panic!("pending return ready")), 43);
    }

    #[test]
    fn lost_readiness_reader_and_session_replacement_fail_closed() {
        let dir = Directory::new();
        let argv = dir.args();
        let args = Args::parse(&argv).unwrap();
        assert_eq!(run(&args, |_| Some(false), || Err(io::ErrorKind::BrokenPipe.into())), 2);
        let mut samples = 0;
        assert_eq!(
            run(
                &args,
                |_| {
                    samples += 1;
                    Some(true)
                },
                || fs::write(dir.0.join("volume.token"), "replacement session")
            ),
            2
        );
        assert_eq!(samples, 1);
    }

    #[test]
    fn only_active_software_watchdogs_are_discovered_and_regular_files_are_not_written() {
        let dir = Directory::new();
        fs::create_dir_all(dir.0.join("dev")).unwrap();
        for (name, state, identity) in [
            ("watchdog0", "active", "Software Watchdog"),
            ("watchdog1", "inactive", "softdog"),
            ("watchdog2", "active", "hardware"),
        ] {
            let path = dir.0.join("sys/class/watchdog").join(name);
            fs::create_dir_all(&path).unwrap();
            fs::write(path.join("state"), state).unwrap();
            fs::write(path.join("identity"), identity).unwrap();
        }
        let nodes = watchdog_nodes(&dir.0);
        assert!(nodes.contains(&dir.0.join("dev/watchdog0")));
        assert!(!nodes.contains(&dir.0.join("dev/watchdog1")));
        assert!(!nodes.contains(&dir.0.join("dev/watchdog2")));
        for path in &nodes {
            fs::write(path, "do not overwrite").unwrap();
        }
        feed_watchdogs(&nodes);
        for path in nodes {
            assert_eq!(fs::read_to_string(path).unwrap(), "do not overwrite");
        }
    }
}
