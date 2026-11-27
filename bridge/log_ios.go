//go:build ios

package bridge

/*
#include <stdlib.h>
#include <os/log.h>

static os_log_t nn_app_log;

static void nn_log(int level, const char *msg) {
	if (!nn_app_log) nn_app_log = os_log_create("space.nimbusgo.native", "app");
	os_log_with_type(nn_app_log, level ? OS_LOG_TYPE_ERROR : OS_LOG_TYPE_DEFAULT, "%{public}s", msg);
}
*/
import "C"

import (
	"bufio"
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

// Logf writes a line to the app's log: the console it was launched from,
// and the system log (Console.app, Xcode, `log stream`).
func Logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "[nimbus-native] "+format+"\n", args...)
}

// An app opened from the home screen has stdout and stderr on /dev/null, so
// fmt.Println, log and panics would go nowhere. Send them to the system log
// instead (subsystem space.nimbusgo.native, category app), as Android sends
// them to logcat. Launched from a console (`nimbus native run`, Xcode), the
// output already shows there and is left alone.
func init() {
	toSystemLog(1, 0)
	toSystemLog(2, 0) // log and fmt.Fprintln(os.Stderr) are ordinary output, not errors
}

func toSystemLog(fd, level int) {
	if !toDevNull(fd) {
		return
	}
	r, w, err := os.Pipe()
	if err != nil {
		return
	}
	if err := syscall.Dup2(int(w.Fd()), fd); err != nil {
		r.Close()
		w.Close()
		return
	}
	go func() {
		sc := bufio.NewScanner(r)
		sc.Buffer(make([]byte, 4096), 64<<10)
		for sc.Scan() {
			msg := C.CString(sc.Text())
			C.nn_log(C.int(level), msg)
			C.free(unsafe.Pointer(msg))
		}
	}()
}

// toDevNull reports whether fd goes nowhere.
func toDevNull(fd int) bool {
	var a, b syscall.Stat_t
	if syscall.Fstat(fd, &a) != nil || syscall.Stat("/dev/null", &b) != nil {
		return false
	}
	return a.Dev == b.Dev && a.Ino == b.Ino
}
