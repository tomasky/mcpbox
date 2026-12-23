/*
 * Small POSIX shims for exit status and daemon lifecycle. Keep networking,
 * configuration, and the MCP protocol in MoonBit.
 */

#include <moonbit.h>
#include <stdlib.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>
#include <pthread.h>

MOONBIT_FFI_EXPORT
void mcpbox_exit(int32_t code) {
  exit((int)code);
}

/* Paths are borrowed, NUL-terminated UTF-8 Bytes from MoonBit. Reject a
 * symlink, a foreign owner, or permissions that disclose the IPC secret. */
MOONBIT_FFI_EXPORT
int32_t mcpbox_private_directory(const unsigned char *path) {
  struct stat st;
  return lstat((const char *)path, &st) == 0 && S_ISDIR(st.st_mode) &&
         st.st_uid == geteuid() && (st.st_mode & 0077) == 0;
}

/* fcntl locks are released by the OS on exit, including crashes. Keep the
 * lock file in place forever: unlinking it would allow two locked inodes.
 * Return -1 for an already-running daemon, -2 for an actual filesystem error.
 * CLOEXEC prevents MCP children from retaining the service's lock descriptor. */
MOONBIT_FFI_EXPORT
int32_t mcpbox_daemon_lock(const unsigned char *path) {
  int fd = open((const char *)path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
  struct stat st;
  if (fd < 0) return -2;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() ||
      (st.st_mode & 0077) != 0) {
    close(fd);
    return -2;
  }
  struct flock lock = {0};
  lock.l_type = F_WRLCK;
  lock.l_whence = SEEK_SET;
  if (fcntl(fd, F_SETLK, &lock) == -1) {
    int busy = errno == EACCES || errno == EAGAIN;
    close(fd);
    return busy ? -1 : -2;
  }
  /* Detach from the invoking terminal; stdio is redirected by the launcher. */
  (void)setsid();
  return fd;
}

MOONBIT_FFI_EXPORT
int32_t mcpbox_is_tty(int32_t fd) {
  return isatty((int)fd) == 1;
}

MOONBIT_FFI_EXPORT
void mcpbox_close_fd(int32_t fd) {
  if (fd >= 0) close((int)fd);
}

MOONBIT_FFI_EXPORT
void mcpbox_signal_child(int32_t pid, int32_t signal_number) {
  if (pid > 0) (void)kill((pid_t)pid, (int)signal_number);
}

/*
 * Stopping a runaway JavaScript script.
 *
 * A QuickJS program that never returns cannot be stopped from MoonBit, but the
 * engine polls an interrupt handler while it runs bytecode. `js.mbt` installs
 * an `InterruptFlag` through the public `Runtime::set_interrupt` API; SIGINT
 * sets that same flag here, so Ctrl-C ends `while (true) {}` the way it ends
 * any other program. The handler is installed only while a script runs.
 *
 * The flag handle is opaque: do not reach into the quickjs wrapper's layout
 * (an earlier version read a `JSRuntime*` from it and crashed when the
 * dependency inserted a `magic` field). Set it through the exported setter.
 */
extern int32_t moonbit_quickjs_interrupt_flag_set(void *flag, int32_t value);

static volatile sig_atomic_t mcpbox_interrupted = 0;
static void *mcpbox_interrupt_flag = NULL;
static struct sigaction mcpbox_previous_sigint;
static int mcpbox_sigint_installed = 0;

static void mcpbox_on_sigint(int signal_number) {
  (void)signal_number;
  mcpbox_interrupted = 1;
  /* The setter is a leaf store into the flag the engine already polls; no
   * allocation, lock or callback runs here. */
  if (mcpbox_interrupt_flag != NULL) {
    (void)moonbit_quickjs_interrupt_flag_set(mcpbox_interrupt_flag, 1);
  }
}

/* Watch for SIGINT and let the engine see it. Safe to call twice. */
MOONBIT_FFI_EXPORT
void mcpbox_js_watch(void *flag) {
  /* A new run starts un-interrupted: the previous run's state would otherwise
   * end this one before it begins. */
  mcpbox_interrupted = 0;
  if (!mcpbox_sigint_installed) {
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = mcpbox_on_sigint;
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_RESTART;
    if (sigaction(SIGINT, &action, &mcpbox_previous_sigint) == 0) {
      mcpbox_sigint_installed = 1;
    }
  }
  /* The async runtime runs user code on a thread that inherits an all-signals
   * block, so SIGINT would sit pending forever. Unblock it on this thread,
   * which is the one the engine runs on. */
  sigset_t unblock;
  sigemptyset(&unblock);
  sigaddset(&unblock, SIGINT);
  (void)pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);
  mcpbox_interrupt_flag = flag;
}

/* Stop listening and restore whatever handled SIGINT before us. */
MOONBIT_FFI_EXPORT
void mcpbox_js_unwatch(void) {
  mcpbox_interrupt_flag = NULL;
  if (mcpbox_sigint_installed) {
    (void)sigaction(SIGINT, &mcpbox_previous_sigint, NULL);
    mcpbox_sigint_installed = 0;
  }
}

/* Whether a SIGINT has arrived, so the CLI can report and exit 130. */
MOONBIT_FFI_EXPORT
int32_t mcpbox_js_interrupted(void) {
  return mcpbox_interrupted != 0;
}
