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
 * engine polls an interrupt handler while it runs bytecode. SIGINT sets a flag
 * that this handler reports, so Ctrl-C ends `while (true) {}` the way it ends
 * any other program. The handler is installed only while a script runs.
 *
 * `moonbit_quickjs_runtime_t` (in justjavac/quickjs) is a single JSRuntime
 * pointer, so the handle arrives here as that pointer inside a one field
 * struct; QuickJS's own header is not on this package's include path.
 */
typedef struct {
  void *runtime;
} mcpbox_quickjs_runtime_t;

/* Public QuickJS API, declared here to avoid including quickjs.h. */
extern void JS_SetInterruptHandler(
  void *rt,
  int (*handler)(void *rt, void *opaque),
  void *opaque
);

static volatile sig_atomic_t mcpbox_interrupted = 0;
static struct sigaction mcpbox_previous_sigint;
static int mcpbox_sigint_installed = 0;

static void mcpbox_on_sigint(int signal_number) {
  (void)signal_number;
  mcpbox_interrupted = 1;
}

static int mcpbox_js_interrupt(void *rt, void *opaque) {
  (void)rt;
  (void)opaque;
  return mcpbox_interrupted != 0;
}

/* Watch for SIGINT and let the engine see it. Safe to call twice. */
MOONBIT_FFI_EXPORT
void mcpbox_js_watch(void *handle) {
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
  if (handle != NULL) {
    void *runtime = ((mcpbox_quickjs_runtime_t *)handle)->runtime;
    if (runtime != NULL) {
      JS_SetInterruptHandler(runtime, mcpbox_js_interrupt, NULL);
    }
  }
}

/* Stop listening and restore whatever handled SIGINT before us. */
MOONBIT_FFI_EXPORT
void mcpbox_js_unwatch(void *handle) {
  if (handle != NULL) {
    void *runtime = ((mcpbox_quickjs_runtime_t *)handle)->runtime;
    if (runtime != NULL) {
      JS_SetInterruptHandler(runtime, NULL, NULL);
    }
  }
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
