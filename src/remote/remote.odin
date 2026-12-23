// Folders on other machines, given as `[user@]host:path` (#57). The walk runs
// on the host in pixe-remote (src/helper), which this package uploads there
// and starts over ssh; library.read_remote reads what it sends. The system
// ssh is used, so ~/.ssh/config, keys and agents work as in a terminal, and
// one ControlMaster connection per host is shared by every command.
package remote

import "core:encoding/hex"
import "core:fmt"
import "core:hash"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "../library"

// The helper for each host system `uname -sm` can report, built by
// build.sh; empty when it wasn't (no zig), which leaves remote folders out.
@(private = "file")
Helper :: struct {
	uname: string,
	arch:  string,
	bin:   string,
}

@(private = "file")
AMD64 :: "../../build/pixe-remote/linux-amd64"
@(private = "file")
ARM64 :: "../../build/pixe-remote/linux-arm64"

@(private = "file")
HELPERS := [?]Helper {
	{"Linux x86_64", "linux-amd64", #load(AMD64, string) when #exists(AMD64) else ""},
	{"Linux aarch64", "linux-arm64", #load(ARM64, string) when #exists(ARM64) else ""},
}

// Exit codes of the script and the helper.
@(private = "file")
EXIT_NO_FOLDER :: 3
@(private = "file")
EXIT_NO_HELPER :: 4 // no build for the host's system
@(private)
EXIT_UPLOAD :: 5 // the helper isn't on the host yet; prints its arch

// The script runs as `sh -c <script> sh <mode> <args...>` under the user's login shell, which
// may be fish or csh: so no single quotes, backslashes or `!` in it. $f is
// the helper's file name for the host's system, with a hash of the binary in
// it, so a changed build is uploaded again. `upload` reads the binary from
// stdin into a temporary file of its own, so two pixes uploading at once
// don't mix their writes, moves it in place and deletes older builds;
// anything else runs the helper.
@(private = "file")
SCRIPT_HEAD :: `case $(uname -sm) in `
@(private = "file")
SCRIPT_TAIL :: `*) echo "pixe-remote has no build for $(uname -sm)" >&2; exit 4;; esac; ` +
	`d=${XDG_CACHE_HOME:-$HOME/.cache}/pixe; ` +
	`if [ "$1" = upload ]; then t=$d/$f.$$.tmp; mkdir -p "$d" && cat > "$t" && chmod 755 "$t" && mv "$t" "$d/$f" || exit 1; ` +
	`for o in "$d"/pixe-remote-*; do case $o in "$d/$f"|*.tmp) ;; *) rm -f "$o";; esac; done; exit 0; fi; ` +
	`if [ -x "$d/$f" ]; then exec "$d/$f" "$@"; fi; echo "$a"; exit 5`

@(private = "file")
script: string // SCRIPT_HEAD, a case per helper and SCRIPT_TAIL, single-quoted for the login shell

@(private = "file")
start_mutex: sync.Mutex // os.process_start isn't thread-safe

Conn :: struct {
	using base: library.Remote, // first, so a ^library.Remote is a ^Conn
	path:       string, // as given after "host:"
	control:    string, // ControlPath, or "" for none
	mutex:      sync.Mutex,
	cancelled:  bool, // pixe is quitting: start nothing more
	scan:       Proc, // the walk, then the upload if needed
	op:         Proc, // a trash or delete
	session:    Session, // thumbnails and previews; see session.odin
}

// An ssh running the script.
@(private)
Proc :: struct {
	p:         os.Process,
	running:   bool, // p may be killed; under Conn.mutex
	out, errs: ^os.File, // read ends of its stdout and stderr
}

// `[user@]host:path` that isn't a local file or folder: the host and the
// path, "." for the home folder when the path is empty. A path relative to
// the home folder, or starting with ~/, is fine.
parse :: proc(arg: string) -> (host, path: string, ok: bool) {
	if ODIN_OS == .Windows || os.exists(arg) do return
	colon := strings.index_byte(arg, ':')
	if colon <= 0 do return
	if slash := strings.index_byte(arg, '/'); slash >= 0 && slash < colon do return
	host, path = arg[:colon], arg[colon + 1:]
	return host, path if path != "" else ".", true
}

// Whether this build carries a helper at all.
available :: proc() -> bool {
	for h in HELPERS do if h.bin != "" do return true
	return false
}

// A connection for `host:path`; ssh starts when the scan opens it.
// `cache_dir` holds the ControlMaster socket ("" for none).
make_conn :: proc(host, path, cache_dir: string) -> ^Conn {
	if script == "" {
		posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN) // an upload to an ssh that died
		b := strings.builder_make()
		strings.write_string(&b, "'" + SCRIPT_HEAD)
		for h in HELPERS {
			if h.bin == "" do continue
			fmt.sbprintf(&b, `"%s") a=%s; f=pixe-remote-%s-%016x;; `, h.uname, h.arch, h.arch, hash.fnv64a(transmute([]u8)h.bin))
		}
		strings.write_string(&b, SCRIPT_TAIL + "'")
		script = strings.to_string(b)
	}
	c := new(Conn)
	c.host = strings.clone(host)
	c.path = strings.clone(path)
	// %C is a 40-character hash of the host, port and user. Socket paths are
	// limited to 104 bytes on macOS, and ssh first makes the master's socket
	// under a temporary name 17 bytes longer (".XXXXXXXXXXXXXXXX"); a longer
	// one goes without a master.
	if cache_dir != "" && len(cache_dir) + len("/ssh-") + 40 + 17 < 104 {
		_ = os.make_directory_all(cache_dir)
		c.control = fmt.aprintf("%s/ssh-%%C", cache_dir)
	}
	c.open = open
	c.close = close
	c.cancel = cancel
	return c
}

destroy_conn :: proc(c: ^Conn) {
	session_destroy(c)
	delete(c.host)
	delete(c.path)
	delete(c.control)
	delete(c.root)
	delete(c.err)
	free(c)
}

@(private = "file")
open :: proc(r: ^library.Remote, flags: []string) -> (out: io.Reader, err: string) {
	c := (^Conn)(r)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "scan", string(hex.encode(transmute([]u8)c.path, context.temp_allocator)))
	append(&args, ..flags)
	if err = start_helper(c, &c.scan, ..args[:]); err != "" do return
	return os.to_reader(c.scan.out), ""
}

// Moves the file at list path `path` ("host:/abs/name") to the host's
// freedesktop.org Trash, or with `permanent` deletes it. Returns "" or why
// not. Waits for the host, so not on the main thread; one at a time.
remove :: proc(c: ^Conn, path: string, permanent: bool) -> string {
	file := string(hex.encode(transmute([]u8)path[len(c.host) + 1:], context.temp_allocator))
	if err := start_helper(c, &c.op, "delete" if permanent else "trash", file); err != "" do return err
	code, msg := finish(c, &c.op)
	if code == 0 do return ""
	return msg if msg != "" else "the host didn't say why"
}

// Starts the helper with `args` (the mode, then its arguments) as `pr`, past
// REMOTE_MAGIC, uploading it first if the host doesn't have this build.
@(private = "file")
start_helper :: proc(c: ^Conn, pr: ^Proc, args: ..string) -> string {
	for attempt in 0 ..< 2 {
		if err := start(c, pr, nil, ..args); err != "" do return err
		magic: [len(library.REMOTE_MAGIC)]u8
		n, _ := io.read_full(os.to_reader(pr.out), magic[:])
		if string(magic[:n]) == library.REMOTE_MAGIC do return ""

		// Not the helper: the script, which says why on stderr (or which
		// helper it needs on stdout).
		code, msg := finish(c, pr)
		if code == EXIT_UPLOAD && attempt == 0 {
			if err := upload(c, pr, strings.trim_space(string(magic[:n]))); err != "" do return err
			continue
		}
		return msg if msg != "" else "pixe-remote didn't start"
	}
	return "pixe-remote didn't start after it was uploaded"
}

// The binary for `arch` goes to the host through stdin, with ssh run as `pr`.
@(private)
upload :: proc(c: ^Conn, pr: ^Proc, arch: string) -> string {
	bin: string
	for h in HELPERS do if h.arch == arch do bin = h.bin
	if bin == "" do return fmt.tprintf("this pixe build has no pixe-remote for %s", arch)
	r, w, perr := os.pipe()
	if perr != nil do return "can't make a pipe"
	err := start(c, pr, r, "upload", "-")
	os.close(r)
	if err != "" {
		os.close(w)
		return err
	}
	_, werr := os.write(w, transmute([]u8)bin)
	os.close(w)
	code, msg := finish(c, pr)
	if code != 0 || werr != nil do return msg if msg != "" else "couldn't copy pixe-remote to the host"
	return ""
}

// Starts ssh running the script with `args` (the mode, then the helper's
// arguments), as `pr`. `stdin` is nil for none.
@(private)
start :: proc(c: ^Conn, pr: ^Proc, stdin: ^os.File, args: ..string) -> string {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, "ssh", "-o", "ServerAliveInterval=15", "-o", "ConnectTimeout=10")
	if c.control != "" {
		control := fmt.tprintf("ControlPath=%s", c.control)
		append(&cmd, "-o", "ControlMaster=auto", "-o", control, "-o", "ControlPersist=10m")
	}
	// `--` so a host can't be taken for an option.
	append(&cmd, "--", c.host, "sh", "-c", script, "sh")
	append(&cmd, ..args)

	out_r, out_w, err1 := os.pipe()
	if err1 != nil do return "can't make a pipe"
	err_r, err_w, err2 := os.pipe()
	if err2 != nil {
		os.close(out_r)
		os.close(out_w)
		return "can't make a pipe"
	}
	sync.guard(&c.mutex)
	if c.cancelled {
		os.close(out_r)
		os.close(out_w)
		os.close(err_r)
		os.close(err_w)
		return "cancelled"
	}
	p, perr: = start_locked(cmd[:], stdin, out_w, err_w)
	os.close(out_w)
	os.close(err_w)
	if perr != nil {
		os.close(out_r)
		os.close(err_r)
		return fmt.tprintf("can't run ssh: %v", perr)
	}
	pr^ = {p, true, out_r, err_r}
	return ""
}

@(private = "file")
start_locked :: proc(cmd: []string, stdin, stdout, stderr: ^os.File) -> (os.Process, os.Error) {
	sync.guard(&start_mutex)
	return os.process_start({command = cmd, stdin = stdin, stdout = stdout, stderr = stderr})
}

// Waits for `pr`, ending it first with `stop` (its output wasn't read to the
// end, so it may be blocked writing, or waiting on its stdin); its exit code,
// and its last line on stderr (or a description of the code) for showing.
@(private)
finish :: proc(c: ^Conn, pr: ^Proc, stop := false) -> (code: int, msg: string) {
	sync.mutex_lock(&c.mutex)
	if stop && pr.running do _ = os.process_kill(pr.p)
	pr.running = false // past this point it may be reaped
	sync.mutex_unlock(&c.mutex)
	state, err := os.process_wait(pr.p)
	// macOS gives an exit status of 255 as 0xFFFFFF.
	code = state.exit_code & 0xFF if err == nil else -1

	// Only what's there already: a ControlPersist master forked from this
	// ssh may keep the pipe open for minutes.
	buf: [4096]u8
	n := 0
	for n < len(buf) {
		if has, _ := os.pipe_has_data(pr.errs); !has do break
		k, rerr := os.read(pr.errs, buf[n:])
		if k <= 0 || rerr != nil do break
		n += k
	}
	os.close(pr.out)
	os.close(pr.errs)
	text := strings.trim_space(string(buf[:n]))
	if i := strings.last_index_byte(text, '\n'); i >= 0 do text = strings.trim_space(text[i + 1:])
	switch {
	case text != "":
		msg = strings.clone(text, context.temp_allocator)
	case code == 0:
	case code == EXIT_NO_FOLDER:
		msg = fmt.tprintf("%s: no such folder", c.path)
	case code == 255:
		// A failed connect says why on stderr; this is ssh's code for
		// anything else going wrong, such as the helper being killed.
		msg = "the connection to the host broke"
	case:
		msg = fmt.tprintf("ssh exited with code %d", code)
	}
	return
}

@(private = "file")
close :: proc(r: ^library.Remote, stop: bool) -> string {
	c := (^Conn)(r)
	code, msg := finish(c, &c.scan, stop)
	if code == 0 || msg == "" do return ""
	return msg
}

// Stops every ssh of the connection: pixe is quitting.
@(private = "file")
cancel :: proc(r: ^library.Remote) {
	c := (^Conn)(r)
	sync.guard(&c.mutex)
	c.cancelled = true
	for pr in ([]^Proc{&c.scan, &c.op, &c.session.serve}) do if pr.running do _ = os.process_kill(pr.p)
	sync.cond_broadcast(&c.session.cond)
}
