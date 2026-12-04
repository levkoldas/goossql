#define _GNU_SOURCE
/* Guest-only companion to interrupt.so, not a replacement fault injector.
 * interrupt.c calls the interposable libc _exit(86) at the chosen boundary.
 * Holding that process group prevents any application cleanup/next syscall;
 * the host freezes NBD then SIGKILLs QEMU. Exit 87 remains a real failure.
 * https://man7.org/linux/man-pages/man2/kill.2.html
 * https://man7.org/linux/man-pages/man2/setsid.2.html
 * https://man7.org/linux/man-pages/man2/_exit.2.html
 */
#include <signal.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <unistd.h>

_Noreturn void _exit(int status)
{
    const char *enabled = getenv("GS_VM_GATE");
    if (status == 86 && enabled != NULL && enabled[0] == '1' && enabled[1] == '\0') {
        /* The runner must create an isolated target session before we can
         * report an actionable cut marker or stop its entire process group. */
        if (getpgrp() != getpid())
            syscall(SYS_exit_group, 87);
        static const char marker[] = "{\"vm_cut\":86}\n";
        if (syscall(SYS_write, 3, marker, sizeof(marker) - 1) != (long)(sizeof(marker) - 1))
            syscall(SYS_exit_group, 87);
        if (syscall(SYS_kill, 0, SIGSTOP) == 0) {
            for (;;)
                syscall(SYS_pause);
        }
        syscall(SYS_exit_group, 87);
    }
    syscall(SYS_exit_group, status);
    __builtin_unreachable();
}
